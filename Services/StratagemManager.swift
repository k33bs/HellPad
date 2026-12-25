import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI
import os.log

private let logger = Logger(subsystem: "com.hellpad.app", category: "stratagem")

class StratagemManager: ObservableObject {
    // dropped @Published: allStratagems is filled once in loadStratagems() during init and never changes after,
    // so the observable notification was wasted work
    private(set) var allStratagems: [Stratagem] = []
    @Published var equippedStratagems: [String] = Array(repeating: "Resupply", count: 8)
    @Published var keybinds: [Keybind] = []
    @Published var flashingSlotIndex: Int? = nil
    @Published var allowedApps: [String] = ["HELLDIVERS 2"]
    @Published var isPaused: Bool = false
    @Published var comboQueue: [Int] = []
    @Published var isExecutingCombo: Bool = false

    @Published var recentStratagemNames: [String] = []

    // Configurable game keybinds
    @Published var superKey: Keybind = Keybind(keyCode: "0x3B", letter: "⌃")  // Default: Control
    @Published var activationMode: ActivationMode = .hold
    @Published var directionalKeys: DirectionalKeybinds = .defaultWASD
    @Published var comboKey: Keybind = Keybind(keyCode: "0x37", letter: "⌘")  // Default: Left Command
    @Published var loadoutKey: Keybind = Keybind(keyCode: "0x3A", letter: "⌥")  // Default: Left Option
    @Published var loadouts: [Loadout] = []
    @Published var activeLoadoutId: UUID? = nil  // nil = dirty/no loadout active
    @Published var hoverPreviewEnabled: Bool = true
    @Published var voiceFeedbackEnabled: Bool = false
    @Published var selectedVoice: String? = nil  // nil = system default
    @Published var voiceVolume: Float = 0.5  // 0.0 to 1.0
    // switched from NSSpeechSynthesizer (deprecated) to AVSpeechSynthesizer. behavior is the same
    // (system voices, volume 0-1, speak text); identifiers differ between the two apis, so we
    // also migrate stale selectedVoice values in loadUserData()
    private let speechSynthesizer = AVSpeechSynthesizer()

    // Available voices for TTS (computed once to avoid repeated I/O)
    let availableVoices: [(identifier: String, name: String)] = {
        AVSpeechSynthesisVoice.speechVoices().map { voice in
            (identifier: voice.identifier, name: voice.name)
        }.sorted { $0.name < $1.name }
    }()
    private var appObserver: NSObjectProtocol?
    // owns the hotkey thread and all state it shares; reports back through handleHotkeyEvent
    private lazy var eventTapManager = EventTapManager { [weak self] event in
        self?.handleHotkeyEvent(event)
    }
    // built together with allStratagems in loadStratagems()
    private var stratagemLookup: [String: Stratagem] = [:]
    private var userDataURL: URL?

    private lazy var loadoutGridReader: LoadoutGridReader = {
        LoadoutGridReader(canonicalStratagemNames: self.allStratagems.map { $0.name })
    }()
    private let loadoutGridReaderQueue = DispatchQueue(
        label: "com.hellpad.loadout-grid-reader", qos: .userInitiated)
    private var isLoadoutGridReaderRunning = false

    #if DEBUG
        private let loadoutGridDebugWindowController = LoadoutGridDebugWindowController()
    #endif

    init() {
        setupUserDataDirectory()
        loadStratagems()
        loadUserData()
        setupAppObserver()
        updateHotkeyConfig()
        eventTapManager.start()
    }

    func recordRecentStratagem(name: String) {
        if recentStratagemNames.first == name {
            return
        }
        recentStratagemNames.removeAll { $0 == name }
        recentStratagemNames.insert(name, at: 0)
        if recentStratagemNames.count > 6 {
            recentStratagemNames = Array(recentStratagemNames.prefix(6))
        }
    }

    // returns the short display name for a stratagem ("500kg Bomb" instead of "Eagle 500kg Bomb"),
    // falling back to the full name if no short alias is set. used by the window title bar.
    func shortName(for stratagemName: String) -> String {
        stratagemLookup[stratagemName]?.short ?? stratagemName
    }

    // the hotkey thread reads the frontmost app's name on every hotkey. NSRunningApplication is
    // documented as thread safe, NSWorkspace isn't, so main tracks the app and hands it over.
    private func setupAppObserver() {
        eventTapManager.setFrontmostApp(NSWorkspace.shared.frontmostApplication)
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [eventTapManager] notification in
            eventTapManager.setFrontmostApp(
                notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    ?? NSWorkspace.shared.frontmostApplication)
        }
    }

    private func setupUserDataDirectory() {
        guard
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else {
            logger.error("Failed to get Application Support directory")
            return
        }

        // application support subfolder name is locked to appName so existing user_data.json keeps loading
        let hellPadDir = appSupport.appendingPathComponent(HBConstants.appName, isDirectory: true)

        // Create directory if it doesn't exist
        if !FileManager.default.fileExists(atPath: hellPadDir.path) {
            try? FileManager.default.createDirectory(
                at: hellPadDir, withIntermediateDirectories: true)
        }

        userDataURL = hellPadDir.appendingPathComponent("user_data.json")

        // Copy default user_data.json from bundle if it doesn't exist in Application Support
        if let bundleURL = Bundle.main.url(forResource: "user_data", withExtension: "json"),
            let userURL = userDataURL,
            !FileManager.default.fileExists(atPath: userURL.path)
        {
            logger.debug("Copying default user_data.json from bundle to: \(userURL.path)")
            try? FileManager.default.copyItem(at: bundleURL, to: userURL)
        }
    }

    private func loadStratagems() {
        // data lives in App Support, seeded from the bundled zip. on a corrupt install walk the
        // rollback chain (previous zip → bundle) before giving up — only the bundle failing is fatal
        func decodeInstalled() -> [Stratagem]? {
            guard let data = try? Data(contentsOf: StratagemDataStore.stratagemsJSONURL) else { return nil }
            return try? JSONDecoder().decode([Stratagem].self, from: data)
        }

        var loaded: [Stratagem]?
        do {
            try StratagemDataStore.seedIfNeeded()
            loaded = decodeInstalled()
            if loaded == nil, (try? StratagemDataStore.revertToPrevious()) != nil {
                logger.error("Installed stratagem data was unreadable — reverted to previous")
                loaded = decodeInstalled()
            }
            if loaded == nil {
                logger.error("Stratagem data unreadable — reinstalling bundled data")
                try StratagemDataStore.installBundled()
                loaded = decodeInstalled()
            }
        } catch {
            logger.error("Stratagem data install failed: \(error.localizedDescription)")
        }

        guard let stratagems = loaded, !stratagems.isEmpty else {
            logger.error("Failed to load stratagem data - FATAL")
            showFatalError(
                message:
                    "Critical Error: stratagem data is missing or corrupt.\n\nPlease reinstall the application."
            )
            return
        }

        // sort by category order (Common, Objectives, Offensive, Supply, Defense)
        allStratagems = stratagems.sorted { $0.categorySortIndex < $1.categorySortIndex }
        // the installer rejects duplicate names; tolerate them here anyway rather than crash on launch
        stratagemLookup = Dictionary(stratagems.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func loadUserData() {
        // Load from Application Support, not bundle
        guard let url = userDataURL,
            FileManager.default.fileExists(atPath: url.path),
            let data = try? Data(contentsOf: url),
            let userData = try? JSONDecoder().decode(UserData.self, from: data)
        else {
            logger.error("Failed to load user_data.json from Application Support")
            setDefaultUserData()
            return
        }

        equippedStratagems = userData.equippedStratagems
        keybinds = userData.keybinds
        allowedApps = userData.allowedApps ?? ["HELLDIVERS 2"]

        // Load new configurable keybind settings (with defaults for backwards compatibility)
        superKey = userData.superKey ?? Keybind(keyCode: "0x3B", letter: "⌃")
        activationMode = userData.activationMode ?? .hold
        directionalKeys = userData.directionalKeys ?? .defaultWASD
        comboKey = userData.comboKey ?? Keybind(keyCode: "0x37", letter: "⌘")
        loadoutKey = userData.loadoutKey ?? Keybind(keyCode: "0x3A", letter: "⌥")

        // Load loadouts (optional for backwards compatibility)
        loadouts = userData.loadouts ?? []
        activeLoadoutId = userData.activeLoadoutId.flatMap { UUID(uuidString: $0) }
        hoverPreviewEnabled = userData.hoverPreviewEnabled ?? true
        voiceFeedbackEnabled = userData.voiceFeedbackEnabled ?? false
        // migrate from old NSSpeechSynthesizer identifiers — if the stored voice id doesn't
        // resolve as an AVSpeechSynthesisVoice we drop it and fall back to the system default
        if let stored = userData.selectedVoice, AVSpeechSynthesisVoice(identifier: stored) == nil {
            selectedVoice = nil
        } else {
            selectedVoice = userData.selectedVoice
        }
        voiceVolume = userData.voiceVolume ?? 0.5
        recentStratagemNames = Array((userData.recentStratagemNames ?? []).prefix(6))
    }

    private func showFatalError(message: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Fatal Error"
            alert.informativeText = message
            alert.alertStyle = .critical
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            NSApplication.shared.terminate(nil)
        }
    }

    private func setDefaultUserData() {
        equippedStratagems = [
            "Resupply", "Reinforce", "Eagle Airstrike", "Eagle 500kg Bomb",
            "Orbital Precision Strike", "Orbital Railcannon Strike",
            "Hellbomb", "SEAF Artillery",
        ]

        keybinds = [
            Keybind(keyCode: "0x11", letter: "T"),
            Keybind(keyCode: "0x10", letter: "Y"),
            Keybind(keyCode: "0x04", letter: "H"),
            Keybind(keyCode: "0x2D", letter: "N"),
            Keybind(keyCode: "0x20", letter: "U"),
            Keybind(keyCode: "0x26", letter: "J"),
            Keybind(keyCode: "0x2E", letter: "M"),
            Keybind(keyCode: "0x28", letter: "K"),
        ]

        recentStratagemNames = []
    }

    /// hands the hotkey thread a fresh copy of everything it needs. called on launch and from
    /// saveUserData(), which every settings change goes through.
    private func updateHotkeyConfig() {
        var config = HotkeyConfig()
        config.slots = equippedStratagems.map { name in
            stratagemLookup[name].map { HotkeyConfig.Slot(name: $0.name, sequence: $0.sequence) }
        }
        for (index, keybind) in keybinds.enumerated() where index < equippedStratagems.count {
            if let keyCode = KeyPressSimulator.keyCode(fromHex: keybind.keyCode) {
                config.slotForKey[keyCode] = index
            }
        }
        config.comboKey = KeyPressSimulator.keyCode(fromHex: comboKey.keyCode)
        config.loadoutKey = KeyPressSimulator.keyCode(fromHex: loadoutKey.keyCode)
        config.superKey = KeyPressSimulator.keyCode(fromHex: superKey.keyCode)
        config.directionalKeys = directionalKeys
        config.activationMode = activationMode
        config.allowedApps = allowedApps
        eventTapManager.update(config)
    }

    private func handleHotkeyEvent(_ event: HotkeyEvent) {
        switch event {
        case .fired(let slot):
            flashingSlotIndex = slot
            DispatchQueue.main.asyncAfter(deadline: .now() + HBConstants.Timing.flashDuration) {
                self.flashingSlotIndex = nil
            }
        case .comboQueue(let slots):
            comboQueue = slots
        case .comboRunning(let isRunning):
            isExecutingCombo = isRunning
        case .paused(let paused):
            isPaused = paused
        case .switchLoadout(let index):
            guard index < loadouts.count else {
                logger.debug("No loadout at index \(index + 1)")
                return
            }
            loadLoadout(id: loadouts[index].id)
        case .readLoadoutGrid:
            triggerLoadoutGridRead()
        }
    }

    private func triggerLoadoutGridRead() {
        guard !isLoadoutGridReaderRunning else { return }
        isLoadoutGridReaderRunning = true
        let reader = loadoutGridReader

        loadoutGridReaderQueue.async {
            defer {
                DispatchQueue.main.async { self.isLoadoutGridReaderRunning = false }
            }

            #if DEBUG
                DispatchQueue.main.async {
                    self.loadoutGridDebugWindowController.loadoutGridReader = reader
                    self.loadoutGridDebugWindowController.show()
                }
                let debugSnapshot = reader.readMissionStratagemDebug()
                if let debugSnapshot {
                    DispatchQueue.main.async {
                        self.loadoutGridDebugWindowController.setSnapshot(debugSnapshot)
                    }
                }
                let names = debugSnapshot?.names
            #else
                let names = reader.readMissionStratagemNames()
            #endif

            guard let names, names.count >= 4 else { return }

            DispatchQueue.main.async {
                var detectedNames: [String] = []
                for i in 0..<4 {
                    let name = names[i]
                    if !name.isEmpty {
                        self.updateEquippedStratagem(at: 2 + i, with: name)
                        detectedNames.append(name)
                    }
                }
                logger.info("Loadout grid read applied to slots 2-5")

                // Voice feedback for detected stratagems
                if self.voiceFeedbackEnabled && !detectedNames.isEmpty {
                    let voiceTexts = detectedNames.compactMap { name -> String? in
                        self.stratagemLookup[name]?.voiceText
                    }
                    if !voiceTexts.isEmpty {
                        // routed through the speak() helper so both speech call sites share one path
                        self.speak("loadout: " + voiceTexts.joined(separator: ", "))
                    }
                }
            }
        }
    }

    func updateEquippedStratagem(at index: Int, with stratagemName: String) {
        guard index < equippedStratagems.count else { return }
        equippedStratagems[index] = stratagemName
        activeLoadoutId = nil  // Mark as dirty - config modified
        saveUserData()
    }

    func startListeningForKeybind(at index: Int) {
        guard index < keybinds.count else { return }
        // let every key through while listening to avoid conflicts
        eventTapManager.setPassThrough(true)
        logger.debug("Listening for new key on slot \(index)")
    }

    func updateKeybind(at index: Int, keyCode: String, letter: String) {
        guard index < keybinds.count else { return }

        // Update keybind
        keybinds[index] = Keybind(keyCode: keyCode, letter: letter)
        activeLoadoutId = nil  // Mark as dirty - config modified

        eventTapManager.setPassThrough(false)
        logger.info("Slot \(index) rebound to '\(letter)'")

        saveUserData()
    }

    func clearKeybind(at index: Int) {
        guard index < keybinds.count else { return }

        // Set to empty keybind (won't trigger on any key)
        keybinds[index] = Keybind(keyCode: "", letter: "")
        activeLoadoutId = nil  // Mark as dirty - config modified

        eventTapManager.setPassThrough(false)
        logger.info("Slot \(index) keybind cleared")

        saveUserData()
    }

    func clearStratagem(at index: Int) {
        guard index < equippedStratagems.count else { return }

        // Set to empty stratagem name (slot will be empty)
        equippedStratagems[index] = ""
        activeLoadoutId = nil  // Mark as dirty - config modified

        logger.info("Slot \(index) stratagem cleared")
        saveUserData()
    }

    func cancelKeybindListening() {
        eventTapManager.setPassThrough(false)
        logger.debug("Rebind cancelled")
    }

    func saveAllSettings() {
        saveUserData()
    }

    private func saveUserData() {
        updateHotkeyConfig()

        // Save to Application Support, not bundle
        let userData = UserData(
            equippedStratagems: equippedStratagems,
            keybinds: keybinds,
            allowedApps: allowedApps,
            superKey: superKey,
            activationMode: activationMode,
            directionalKeys: directionalKeys,
            comboKey: comboKey,
            loadoutKey: loadoutKey,
            loadouts: loadouts,
            activeLoadoutId: activeLoadoutId?.uuidString,
            hoverPreviewEnabled: hoverPreviewEnabled,
            voiceFeedbackEnabled: voiceFeedbackEnabled,
            selectedVoice: selectedVoice,
            voiceVolume: voiceVolume,
            recentStratagemNames: recentStratagemNames
        )
        guard let data = try? JSONEncoder().encode(userData),
            let url = userDataURL
        else {
            logger.error("Failed to save user_data.json - no valid URL")
            return
        }

        do {
            try data.write(to: url, options: .atomic)
            logger.debug("User data saved to: \(url.path)")
        } catch {
            logger.error("Failed to write user_data.json: \(error.localizedDescription)")
        }
    }

    // MARK: - Game Keybind Settings

    func updateSuperKey(keyCode: String, letter: String) {
        superKey = Keybind(keyCode: keyCode, letter: letter)
        saveUserData()
        logger.info("Super key updated to '\(letter)'")
    }

    func updateActivationMode(_ mode: ActivationMode) {
        activationMode = mode
        saveUserData()
        logger.info("Activation mode updated to '\(mode.rawValue)'")
    }

    func updateDirectionalKey(_ direction: String, keyCode: String, letter: String) {
        let newKeybind = Keybind(keyCode: keyCode, letter: letter)
        switch direction {
        case "up":
            directionalKeys.up = newKeybind
        case "down":
            directionalKeys.down = newKeybind
        case "left":
            directionalKeys.left = newKeybind
        case "right":
            directionalKeys.right = newKeybind
        default:
            return
        }
        saveUserData()
        logger.info("Directional key '\(direction)' updated to '\(letter)'")
    }

    func updateComboKey(keyCode: String, letter: String) {
        comboKey = Keybind(keyCode: keyCode, letter: letter)
        saveUserData()
        logger.info("Combo key updated to '\(letter)'")
    }

    func updateLoadoutKey(keyCode: String, letter: String) {
        loadoutKey = Keybind(keyCode: keyCode, letter: letter)
        saveUserData()
        logger.info("Loadout key updated to '\(letter)'")
    }

    // MARK: - Loadout Management

    func saveLoadout(name: String, overwriteId: UUID? = nil) {
        let loadout = Loadout(
            id: overwriteId ?? UUID(),
            name: name,
            equippedStratagems: equippedStratagems,
            keybinds: keybinds
        )

        if let overwriteId = overwriteId,
            let index = loadouts.firstIndex(where: { $0.id == overwriteId })
        {
            // Overwrite existing loadout
            loadouts[index] = loadout
            logger.info("Overwrote loadout: \(name)")
        } else {
            // Add new loadout
            loadouts.append(loadout)
            logger.info("Saved new loadout: \(name)")
        }

        activeLoadoutId = loadout.id
        saveUserData()
    }

    func loadLoadout(id: UUID) {
        guard let loadout = loadouts.first(where: { $0.id == id }) else {
            logger.error("Loadout not found: \(id)")
            return
        }

        equippedStratagems = loadout.equippedStratagems
        keybinds = loadout.keybinds
        activeLoadoutId = id

        eventTapManager.setPassThrough(false)
        saveUserData()
        logger.info("Loaded loadout: \(loadout.name)")

        if voiceFeedbackEnabled {
            // see speak() helper — picks current voice + volume and submits an AVSpeechUtterance
            speak("\(loadout.name) loaded")
        }
    }

    // builds an AVSpeechUtterance with the user's selected voice and current volume, then queues it
    // on the synthesizer. centralizing this keeps the two callers (loadout grid read + loadLoadout)
    // identical in behavior.
    private func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceId = selectedVoice, let voice = AVSpeechSynthesisVoice(identifier: voiceId) {
            utterance.voice = voice
        }
        utterance.volume = voiceVolume
        speechSynthesizer.speak(utterance)
    }

    func deleteLoadout(id: UUID) {
        loadouts.removeAll { $0.id == id }

        // If deleted loadout was active, clear active state
        if activeLoadoutId == id {
            activeLoadoutId = nil
        }

        saveUserData()
        logger.info("Deleted loadout: \(id)")
    }

    func renameLoadout(id: UUID, to newName: String) {
        guard let index = loadouts.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        loadouts[index].name = trimmed
        saveUserData()
        logger.info("Renamed loadout to: \(trimmed)")
    }

    // MARK: - Loadout Export/Import

    /// Export loadouts to JSON data
    func exportLoadouts(_ loadoutsToExport: [Loadout]) -> Data? {
        let export = LoadoutExport(loadouts: loadoutsToExport)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            let data = try encoder.encode(export)
            logger.info("Exported \(loadoutsToExport.count) loadout(s) (format v\(export.version))")
            return data
        } catch {
            logger.error("Failed to encode loadouts for export: \(error.localizedDescription)")
            return nil
        }
    }

    /// Import loadouts from JSON data
    /// Returns the number of loadouts imported, or nil on failure
    func importLoadouts(from data: Data) -> Int? {
        let decoder = JSONDecoder()

        do {
            let imported = try decoder.decode(LoadoutExport.self, from: data)
            logger.info("Importing loadouts export (format v\(imported.version))")
            var importCount = 0

            for loadout in imported.loadouts {
                // VALIDATION: Ensure arrays are exactly size 8 to prevent crashes
                var safeStratagems = loadout.equippedStratagems
                var safeKeybinds = loadout.keybinds

                // Pad or trim stratagems to exactly 8
                if safeStratagems.count < 8 {
                    safeStratagems.append(
                        contentsOf: Array(repeating: "", count: 8 - safeStratagems.count))
                } else if safeStratagems.count > 8 {
                    safeStratagems = Array(safeStratagems.prefix(8))
                }

                // Pad or trim keybinds to exactly 8
                if safeKeybinds.count < 8 {
                    safeKeybinds.append(
                        contentsOf: Array(
                            repeating: Keybind(keyCode: "", letter: ""),
                            count: 8 - safeKeybinds.count))
                } else if safeKeybinds.count > 8 {
                    safeKeybinds = Array(safeKeybinds.prefix(8))
                }

                // Generate new UUID to avoid conflicts
                let newLoadout = Loadout(
                    id: UUID(),
                    name: generateUniqueImportName(baseName: loadout.name),
                    equippedStratagems: safeStratagems,
                    keybinds: safeKeybinds
                )
                loadouts.append(newLoadout)
                importCount += 1
            }

            if importCount > 0 {
                saveUserData()
                logger.info("Imported \(importCount) loadout(s)")
            }

            return importCount
        } catch {
            logger.error("Failed to decode loadouts for import: \(error.localizedDescription)")
            return nil
        }
    }

    /// Generate a unique name for imported loadout, avoiding duplicates
    private func generateUniqueImportName(baseName: String) -> String {
        // Check if name already exists
        if !loadouts.contains(where: { $0.name == baseName }) {
            return baseName
        }

        // Find a unique name by appending "(imported)" or number
        var counter = 1
        var name = "\(baseName) (imported)"
        while loadouts.contains(where: { $0.name == name }) {
            counter += 1
            name = "\(baseName) (imported \(counter))"
        }
        return name
    }
}
