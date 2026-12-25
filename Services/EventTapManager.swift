import AppKit
import CoreGraphics
import Foundation
import os.log

private nonisolated let logger = Logger(subsystem: "com.hellpad.app", category: "input")

/// everything the tap thread needs to act on a keypress, resolved up front so it never has to
/// read main-actor state. replaced as a whole whenever settings change.
nonisolated struct HotkeyConfig: Sendable {
    struct Slot: Sendable {
        let name: String
        let sequence: [String]
    }

    var slots: [Slot?] = []  // nil = empty slot or unknown stratagem
    var slotForKey: [CGKeyCode: Int] = [:]
    var comboKey: CGKeyCode?
    var loadoutKey: CGKeyCode?
    var superKey: CGKeyCode?
    var directionalKeys: DirectionalKeybinds = .defaultWASD
    var activationMode: ActivationMode = .hold
    var allowedApps: [String] = []
}

/// what the tap reports back to the UI, always delivered on the main thread
nonisolated enum HotkeyEvent: Sendable {
    case fired(slot: Int)
    case comboQueue([Int])
    case comboRunning(Bool)
    case paused(Bool)
    case switchLoadout(Int)
    case readLoadoutGrid
}

/// owns the global event tap and runs stratagems. the tap lives on its own thread, so a busy main
/// thread can neither delay the user's keyboard nor get the tap disabled by the system.
///
/// threads: `lock` guards `state`, which main, the tap thread and `executionQueue` all touch.
/// `eventTap` and `wasComboKeyHeld` belong to the tap thread alone.
nonisolated final class EventTapManager: @unchecked Sendable {
    private struct State {
        var config = HotkeyConfig()
        var frontmostApp: NSRunningApplication?
        var isPassThrough = false  // a slot is being rebound: leave every key alone
        var isPaused = false
        var activeRuns = 0  // stratagems/combos queued or executing; > 0 blocks new hotkeys
        var comboQueue: [Int] = []
        var activeCombo: Int?  // id of the combo allowed to run; cancelling clears it
        var lastComboID = 0
    }

    private let lock = NSLock()
    private var state = State()
    private let keySimulator = KeyPressSimulator()
    private let executionQueue = DispatchQueue(label: "com.hellpad.stratagem-execution", qos: .userInitiated)
    // signalled by mouse clicks and by cancelling, only while a combo is active
    private let comboSignal = DispatchSemaphore(value: 0)
    private let onEvent: @MainActor @Sendable (HotkeyEvent) -> Void

    private var eventTap: CFMachPort?
    private var wasComboKeyHeld = false

    init(onEvent: @escaping @MainActor @Sendable (HotkeyEvent) -> Void) {
        self.onEvent = onEvent
    }

    // MARK: - Called from main

    /// creates the tap once, for the lifetime of the app. settings changes go through `update`.
    func start() {
        // the thread keeps self alive, which the unretained refcon in the tap callback relies on
        let thread = Thread { self.runTap() }
        thread.name = "com.hellpad.event-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func update(_ config: HotkeyConfig) {
        lock.withLock { state.config = config }
    }

    func setFrontmostApp(_ app: NSRunningApplication?) {
        lock.withLock { state.frontmostApp = app }
    }

    func setPassThrough(_ enabled: Bool) {
        lock.withLock { state.isPassThrough = enabled }
    }

    // MARK: - Tap thread

    private func runTap() {
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                let manager = Unmanaged<EventTapManager>.fromOpaque(refcon!).takeUnretainedValue()
                return manager.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logger.error("Failed to create event tap - accessibility permissions may be missing")
            DispatchQueue.main.async { Self.showPermissionAlertAndQuit() }
            return
        }

        eventTap = tap
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        // the system reports a disabled tap through the tap itself, but that notice can arrive many
        // seconds late, so check once a second as well
        let watchdog = Timer(timeInterval: 1, repeats: true) { _ in
            if let tap = self.eventTap, !CGEvent.tapIsEnabled(tap: tap) { self.reenableTap(reason: "found by check") }
        }
        watchdog.tolerance = 0.5
        RunLoop.current.add(watchdog, forMode: .common)
        CFRunLoopRun()
    }

    /// without this, every hotkey stops until HellPad is restarted. skipped while Accessibility is
    /// revoked, so a tap without permission can't hold up input; the watchdog retries until it is back.
    private func reenableTap(reason: String) {
        guard let eventTap, AXIsProcessTrusted() else { return }
        CGEvent.tapEnable(tap: eventTap, enable: true)
        logger.error("Event tap was disabled by the system (\(reason, privacy: .public)), re-enabled")
    }

    /// returns true to swallow the event
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            reenableTap(reason: type == .tapDisabledByTimeout ? "timeout" : "user input")
            return false

        case .keyDown:
            let current = lock.withLock { state }
            wasComboKeyHeld = Self.isHeld(current.config.comboKey)
            guard !current.isPassThrough else { return false }

            let decision = Self.decide(
                keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
                isCtrlHeld: event.flags.contains(.maskControl),
                config: current.config,
                isPaused: current.isPaused,
                isExecuting: current.activeRuns > 0,
                isHeld: Self.isHeld,
                isAllowedApp: { Self.isAllowed(current.frontmostApp, in: current.config.allowedApps) },
                isHellPadFrontmost: { current.frontmostApp?.processIdentifier == getpid() }
            )
            // a held key repeats: swallow the repeats like the first press, but act only once
            if let action = decision.action, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                perform(action, config: current.config)
            }
            return decision.consume

        case .keyUp:
            // non-modifier combo keys release here, modifiers arrive as flagsChanged
            let comboKey = lock.withLock { state.config.comboKey }
            if CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)) == comboKey, wasComboKeyHeld {
                wasComboKeyHeld = false
                startQueuedCombo()
            }
            return false

        case .flagsChanged:
            let isComboKeyHeld = Self.isHeld(lock.withLock { state.config.comboKey })
            if wasComboKeyHeld && !isComboKeyHeld {
                startQueuedCombo()
            }
            wasComboKeyHeld = isComboKeyHeld
            return false

        case .leftMouseDown:
            // player threw the stratagem, let the combo continue
            if lock.withLock({ state.activeCombo != nil }) {
                comboSignal.signal()
            }
            return false

        default:
            return false
        }
    }

    /// physical key state; ignores the virtual keys our own simulated events press
    private static func isHeld(_ keyCode: CGKeyCode?) -> Bool {
        guard let keyCode else { return false }
        return CGEventSource.keyState(.hidSystemState, key: keyCode)
    }

    private static func isAllowed(_ app: NSRunningApplication?, in allowedApps: [String]) -> Bool {
        // a quit app stays "frontmost" until another one activates
        guard let app, !app.isTerminated, let name = app.localizedName else { return false }
        return allowedApps.contains { name.localizedCaseInsensitiveContains($0) }
    }

    // MARK: - Decision

    enum Action: Equatable {
        case cancelCombo, togglePause, readLoadoutGrid
        case switchLoadout(Int), queueSlot(Int), fireSlot(Int)
    }

    /// maps a key press to what HellPad does with it. pure, so runSelfChecks() can cover it.
    static func decide(
        keyCode: CGKeyCode,
        isCtrlHeld: Bool,
        config: HotkeyConfig,
        isPaused: Bool,
        isExecuting: Bool,
        isHeld: (CGKeyCode?) -> Bool,
        isAllowedApp: () -> Bool,
        isHellPadFrontmost: () -> Bool
    ) -> (consume: Bool, action: Action?) {
        // ComboKey+ESC cancels any active combo
        if keyCode == HBConstants.KeyCode.escape, isHeld(config.comboKey), isAllowedApp() {
            return (true, .cancelCombo)
        }

        // Ctrl+P toggles pause
        if keyCode == HBConstants.KeyCode.pause, isCtrlHeld, isAllowedApp() {
            return (true, .togglePause)
        }

        // LoadoutKey+0 reads the loadout from the screen, LoadoutKey+1-9 switches loadouts
        let loadoutIndex = HBConstants.KeyCode.loadoutIndex(for: keyCode)
        if keyCode == HBConstants.KeyCode.zero || loadoutIndex != nil,
           isHeld(config.loadoutKey), isAllowedApp() || isHellPadFrontmost() {
            return (true, loadoutIndex.map(Action.switchLoadout) ?? .readLoadoutGrid)
        }

        if isPaused { return (false, nil) }

        guard let slot = config.slotForKey[keyCode] else {
            // swallow the combo key itself in the game so it doesn't type
            return (keyCode == config.comboKey && isAllowedApp(), nil)
        }

        if isExecuting { return (true, nil) }

        // super key physically held = the player is using the stratagem menu by hand
        guard isAllowedApp(), !isHeld(config.superKey) else { return (false, nil) }

        return (true, isHeld(config.comboKey) ? .queueSlot(slot) : .fireSlot(slot))
    }

    private func perform(_ action: Action, config: HotkeyConfig) {
        switch action {
        case .cancelCombo:
            let wasRunning = lock.withLock {
                defer {
                    state.comboQueue = []
                    state.activeCombo = nil
                }
                return state.activeCombo != nil
            }
            if wasRunning { comboSignal.signal() }
            emit(.comboQueue([]))
            emit(.comboRunning(false))

        case .togglePause:
            let isPaused = lock.withLock {
                state.isPaused.toggle()
                return state.isPaused
            }
            logger.info("HellPad \(isPaused ? "PAUSED" : "ACTIVE", privacy: .public)")
            emit(.paused(isPaused))

        case .readLoadoutGrid:
            emit(.readLoadoutGrid)

        case .switchLoadout(let index):
            emit(.switchLoadout(index))

        case .queueSlot(let slot):
            let queue = lock.withLock {
                if !state.comboQueue.contains(slot) { state.comboQueue.append(slot) }
                return state.comboQueue
            }
            emit(.comboQueue(queue))

        case .fireSlot(let slot):
            lock.withLock { state.activeRuns += 1 }
            emit(.fired(slot: slot))
            executionQueue.async {
                self.execute(slot: slot, config: config)
                self.lock.withLock { self.state.activeRuns -= 1 }
            }
        }
    }

    // MARK: - Execution

    private func startQueuedCombo() {
        let combo: (id: Int, slots: [Int], config: HotkeyConfig)? = lock.withLock {
            guard !state.isPassThrough, state.activeCombo == nil, !state.comboQueue.isEmpty else { return nil }
            let slots = state.comboQueue
            state.comboQueue = []
            state.lastComboID += 1
            state.activeCombo = state.lastComboID
            state.activeRuns += 1
            return (state.lastComboID, slots, state.config)
        }
        guard let combo else { return }

        logger.info("Starting combo with \(combo.slots.count) stratagems")
        emit(.comboQueue([]))
        emit(.comboRunning(true))
        executionQueue.async {
            self.runCombo(id: combo.id, slots: combo.slots, config: combo.config)
        }
    }

    private func runCombo(id: Int, slots: [Int], config: HotkeyConfig) {
        // short delay lets the combo key fully release before we start
        Thread.sleep(forTimeInterval: HBConstants.Timing.ctrlReleaseDelay)

        for (index, slot) in slots.enumerated() {
            guard isActive(combo: id) else { break }
            execute(slot: slot, config: config)
            guard index < slots.count - 1 else { break }

            // drop clicks made while the keys were still being pressed, then give the player 3 seconds
            // to throw. cancelling clears activeCombo before it signals, so checking between the drain
            // and the wait means a drained cancel is still noticed.
            while comboSignal.wait(timeout: .now()) == .success {}
            guard isActive(combo: id) else { break }
            guard comboSignal.wait(timeout: .now() + HBConstants.Timing.comboWaitTimeout) == .success else {
                logger.info("Combo timed out, stopping")
                break
            }
            guard isActive(combo: id) else { break }
            usleep(HBConstants.Timing.afterMouseClick)
        }

        let finished = lock.withLock {
            state.activeRuns -= 1
            guard state.activeCombo == id else { return false }  // cancelled, already reported
            state.activeCombo = nil
            return true
        }
        if finished { emit(.comboRunning(false)) }
    }

    private func isActive(combo id: Int) -> Bool {
        lock.withLock { state.activeCombo == id }
    }

    private func execute(slot: Int, config: HotkeyConfig) {
        guard config.slots.indices.contains(slot), let stratagem = config.slots[slot],
              let superKey = config.superKey else { return }
        logger.info("Executing stratagem: \(stratagem.name)")
        keySimulator.executeStratagem(
            sequence: stratagem.sequence,
            superKeyCode: superKey,
            directionalKeys: config.directionalKeys,
            activationMode: config.activationMode
        )
    }

    private func emit(_ event: HotkeyEvent) {
        DispatchQueue.main.async { self.onEvent(event) }
    }

    @MainActor
    private static func showPermissionAlertAndQuit() {
        let alert = NSAlert()
        alert.messageText = "Accessibility Permission Required"
        alert.informativeText = "HellPad needs Accessibility permissions to monitor keyboard input.\n\nPlease grant permissions in:\nSystem Settings > Privacy & Security > Accessibility"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Quit")

        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Debug self-checks

#if DEBUG
extension EventTapManager {
    /// covers every branch of decide(): what gets swallowed and what gets triggered
    static func runSelfChecks() {
        let combo: CGKeyCode = 0x37, loadout: CGKeyCode = 0x3A, superKey: CGKeyCode = 0x3B, slotKey: CGKeyCode = 0x11
        let config = HotkeyConfig(slotForKey: [slotKey: 3], comboKey: combo, loadoutKey: loadout, superKey: superKey)

        func check(_ key: CGKeyCode, held: Set<CGKeyCode> = [], ctrl: Bool = false, paused: Bool = false,
                   executing: Bool = false, allowed: Bool = true, hellPad: Bool = false,
                   _ consume: Bool, _ action: Action?, line: UInt = #line) {
            let result = decide(
                keyCode: key, isCtrlHeld: ctrl, config: config, isPaused: paused, isExecuting: executing,
                isHeld: { $0.map(held.contains) ?? false }, isAllowedApp: { allowed }, isHellPadFrontmost: { hellPad })
            assert(result.consume == consume && result.action == action, "decide() check on line \(line): got \(result)")
        }

        let esc = HBConstants.KeyCode.escape, p = HBConstants.KeyCode.pause, zero = HBConstants.KeyCode.zero
        let two = HBConstants.KeyCode.numberKeys[1]
        check(slotKey, true, .fireSlot(3))
        check(slotKey, held: [combo], true, .queueSlot(3))
        check(slotKey, held: [superKey], false, nil)
        check(slotKey, executing: true, true, nil)
        check(slotKey, paused: true, false, nil)
        check(slotKey, allowed: false, false, nil)
        check(0x00, false, nil)
        check(combo, true, nil)
        check(combo, allowed: false, false, nil)
        check(esc, held: [combo], executing: true, true, .cancelCombo)
        check(esc, false, nil)
        check(p, ctrl: true, paused: true, true, .togglePause)
        check(p, ctrl: true, allowed: false, false, nil)
        check(p, false, nil)
        check(zero, held: [loadout], true, .readLoadoutGrid)
        check(two, held: [loadout], allowed: false, hellPad: true, true, .switchLoadout(1))
        check(two, held: [loadout], allowed: false, false, nil)
        check(two, false, nil)
        logger.debug("EventTapManager self-checks passed")
    }
}
#endif
