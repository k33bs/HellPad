import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Custom UTType for .hellpad loadout files
extension UTType {
    static let hellpadLoadout = UTType(exportedAs: "com.hellpad.loadout", conformingTo: .json)
}

struct AppSettingsView: View {
    @ObservedObject var stratagemManager: StratagemManager
    @ObservedObject var dataController: StratagemDataController
    @State private var runningApps: [RunningApp] = []
    @State private var selectedTab = 0

    var body: some View {
        VStack(spacing: 0) {
            // Tab bar
            HStack(spacing: 0) {
                TabButton(title: "Apps", isSelected: selectedTab == 0) {
                    selectedTab = 0
                }
                TabButton(title: "Controls", isSelected: selectedTab == 1) {
                    selectedTab = 1
                }
                TabButton(title: "Loadouts", isSelected: selectedTab == 2) {
                    selectedTab = 2
                }
                TabButton(title: "Data", isSelected: selectedTab == 3) {
                    selectedTab = 3
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 8)

            Divider()
                .padding(.top, 8)

            // Tab content - use ZStack to prevent layout shifts
            ZStack(alignment: .topLeading) {
                AppsTabView(stratagemManager: stratagemManager, runningApps: $runningApps)
                    .opacity(selectedTab == 0 ? 1 : 0)

                ControlsTabView(stratagemManager: stratagemManager)
                    .opacity(selectedTab == 1 ? 1 : 0)

                LoadoutsTabView(stratagemManager: stratagemManager)
                    .opacity(selectedTab == 2 ? 1 : 0)

                DataTabView(controller: dataController, stratagemCount: stratagemManager.allStratagems.count)
                    .opacity(selectedTab == 3 ? 1 : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 500, height: 460)
        .onAppear {
            loadRunningApps()
        }
    }

    private func loadRunningApps() {
        let workspace = NSWorkspace.shared
        runningApps = workspace.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in
                guard let name = app.localizedName else { return nil }
                return RunningApp(name: name, icon: app.icon)
            }
            .sorted { $0.name < $1.name }
    }
}

// MARK: - Tab Button

struct TabButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .primary : .secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        // the first tab took keyboard focus whenever the window became key, drawing a permanent
        // accent-colored ring around "Apps". same fix as the picker icons in v1.1.8.
        .focusable(false)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        )
    }
}

// MARK: - Apps Tab

struct AppsTabView: View {
    @ObservedObject var stratagemManager: StratagemManager
    @Binding var runningApps: [RunningApp]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hotkeys will only work when these apps are active:")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 16) {
                // Left side: Currently allowed apps
                VStack(alignment: .leading, spacing: 8) {
                    Text("Allowed Apps")
                        .font(.subheadline)
                        .fontWeight(.medium)

                    List {
                        ForEach(stratagemManager.allowedApps, id: \.self) { appName in
                            HStack {
                                Text(appName)
                                Spacer()
                                Button(action: {
                                    stratagemManager.allowedApps.removeAll { $0 == appName }
                                    stratagemManager.saveAllSettings()
                                }) {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Divider()

                // Right side: Running apps selector
                VStack(alignment: .leading, spacing: 8) {
                    Text("Running Apps")
                        .font(.subheadline)
                        .fontWeight(.medium)

                    List {
                        ForEach(runningApps, id: \.name) { app in
                            HStack {
                                if let icon = app.icon {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 16, height: 16)
                                }
                                Text(app.name)
                                Spacer()
                                Button(action: {
                                    if !stratagemManager.allowedApps.contains(app.name) {
                                        stratagemManager.allowedApps.append(app.name)
                                        stratagemManager.saveAllSettings()
                                    }
                                }) {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundColor(.green)
                                }
                                .buttonStyle(.plain)
                                .disabled(stratagemManager.allowedApps.contains(app.name))
                            }
                        }
                    }

                    Button("Refresh") {
                        let workspace = NSWorkspace.shared
                        runningApps = workspace.runningApplications
                            .filter { $0.activationPolicy == .regular }
                            .compactMap { app in
                                guard let name = app.localizedName else { return nil }
                                return RunningApp(name: name, icon: app.icon)
                            }
                            .sorted { $0.name < $1.name }
                    }
                }
            }
        }
        .padding()
    }
}

// MARK: - Controls Tab

struct ControlsTabView: View {
    @ObservedObject var stratagemManager: StratagemManager
    @State private var listeningFor: KeybindTarget? = nil
    @State private var keyEventMonitor: Any? = nil
    @State private var flagsEventMonitor: Any? = nil

    enum KeybindTarget: Equatable {
        case superKey
        case comboKey
        case loadoutKey
        case directional(String)  // "up", "down", "left", "right"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Stratagem Menu Key
                VStack(alignment: .leading, spacing: 8) {
                Text("Stratagem Menu Key")
                    .font(.subheadline)
                    .fontWeight(.medium)

                HStack {
                    KeybindButton(
                        label: getKeyLabel(for: .superKey),
                        isListening: listeningFor == .superKey
                    ) {
                        startListening(for: .superKey)
                    }

                    Text("The key that opens the stratagem menu in-game")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Divider()

            // Combo Queue Key
            VStack(alignment: .leading, spacing: 8) {
                Text("Combo Queue Key")
                    .font(.subheadline)
                    .fontWeight(.medium)

                HStack {
                    KeybindButton(
                        label: getKeyLabel(for: .comboKey),
                        isListening: listeningFor == .comboKey
                    ) {
                        startListening(for: .comboKey)
                    }

                    Text("Hold this key + hotkeys to queue multiple stratagems")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Divider()

            // Loadout Switch Key
            VStack(alignment: .leading, spacing: 8) {
                Text("Loadout Switch Key")
                    .font(.subheadline)
                    .fontWeight(.medium)

                HStack {
                    KeybindButton(
                        label: getKeyLabel(for: .loadoutKey),
                        isListening: listeningFor == .loadoutKey
                    ) {
                        startListening(for: .loadoutKey)
                    }

                    Text("Hold this key + 1-9 to switch loadouts")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Divider()

            // Activation Mode
            VStack(alignment: .leading, spacing: 8) {
                Text("Activation Mode")
                    .font(.subheadline)
                    .fontWeight(.medium)

                // added a real accessibility label and hid it visually; voiceover now reads
                // "Activation mode" instead of the previous empty/unlabeled picker
                Picker("Activation mode", selection: Binding(
                    get: { stratagemManager.activationMode },
                    set: { stratagemManager.updateActivationMode($0) }
                )) {
                    Text("Hold").tag(ActivationMode.hold)
                    Text("Toggle").tag(ActivationMode.toggle)
                }
                .labelsHidden()
                .pickerStyle(SegmentedPickerStyle())
                .frame(width: 200)

                Text(stratagemManager.activationMode == .hold
                    ? "Hold the menu key while pressing directions"
                    : "Press menu key once, then press directions")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            // Directional Keys
            VStack(alignment: .leading, spacing: 8) {
                Text("Directional Keys")
                    .font(.subheadline)
                    .fontWeight(.medium)

                HStack(spacing: 40) {
                    // Cross pattern for directional keys
                    VStack(spacing: 4) {
                        KeybindButton(
                            label: getKeyLabel(for: .directional("up")),
                            isListening: listeningFor == .directional("up")
                        ) {
                            startListening(for: .directional("up"))
                        }

                        HStack(spacing: 4) {
                            KeybindButton(
                                label: getKeyLabel(for: .directional("left")),
                                isListening: listeningFor == .directional("left")
                            ) {
                                startListening(for: .directional("left"))
                            }

                            KeybindButton(
                                label: getKeyLabel(for: .directional("down")),
                                isListening: listeningFor == .directional("down")
                            ) {
                                startListening(for: .directional("down"))
                            }

                            KeybindButton(
                                label: getKeyLabel(for: .directional("right")),
                                isListening: listeningFor == .directional("right")
                            ) {
                                startListening(for: .directional("right"))
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Click a key to rebind")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("Press ESC to cancel")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Divider()

            // Hover Preview
            VStack(alignment: .leading, spacing: 8) {
                // simplified the manual Binding wrapper — direct $ binding with onChange does the same
                // job (write the new value, then persist) and reads more clearly
                Toggle(isOn: $stratagemManager.hoverPreviewEnabled) {
                    Text("Hover Preview")
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .toggleStyle(.switch)
                .onChange(of: stratagemManager.hoverPreviewEnabled) { _ in
                    stratagemManager.saveAllSettings()
                }

                Text("Show magnified icon when hovering in stratagem picker")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            // Voice Feedback
            VStack(alignment: .leading, spacing: 8) {
                // same simplification as Hover Preview above — direct $ binding plus onChange
                Toggle(isOn: $stratagemManager.voiceFeedbackEnabled) {
                    Text("Voice Feedback")
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .toggleStyle(.switch)
                .onChange(of: stratagemManager.voiceFeedbackEnabled) { _ in
                    stratagemManager.saveAllSettings()
                }

                Text("Speak loadout name when switching loadouts")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Text("Tip: Download better voices in System Settings → Accessibility → Spoken Content → System Voice → ⓘ → Voice")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .italic()

                if stratagemManager.voiceFeedbackEnabled {
                    Picker("Voice", selection: Binding(
                        get: { stratagemManager.selectedVoice ?? "" },
                        set: {
                            stratagemManager.selectedVoice = $0.isEmpty ? nil : $0
                            stratagemManager.saveAllSettings()
                        }
                    )) {
                        Text("System Default").tag("")
                        ForEach(stratagemManager.availableVoices, id: \.identifier) { voice in
                            Text(voice.name).tag(voice.identifier)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 200)

                    HStack {
                        Text("Volume")
                            .font(.caption)
                        Slider(value: Binding(
                            get: { Double(stratagemManager.voiceVolume) },
                            set: { stratagemManager.voiceVolume = Float($0) }
                        ), in: 0...1) { isEditing in
                            if !isEditing {
                                stratagemManager.saveAllSettings()
                            }
                        }
                        .frame(maxWidth: 150)
                    }
                }
            }
        }
        .padding()
        }
        .onDisappear {
            stopListening()
        }
    }

    private func getKeyLabel(for target: KeybindTarget) -> String {
        if listeningFor == target {
            return "..."
        }

        switch target {
        case .superKey:
            return stratagemManager.superKey.letter
        case .comboKey:
            return stratagemManager.comboKey.letter
        case .loadoutKey:
            return stratagemManager.loadoutKey.letter
        case .directional(let direction):
            switch direction {
            case "up": return stratagemManager.directionalKeys.up.letter
            case "down": return stratagemManager.directionalKeys.down.letter
            case "left": return stratagemManager.directionalKeys.left.letter
            case "right": return stratagemManager.directionalKeys.right.letter
            default: return "?"
            }
        }
    }

    private func startListening(for target: KeybindTarget) {
        listeningFor = target
        setupKeyMonitor()
    }

    private func stopListening() {
        listeningFor = nil
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
        if let monitor = flagsEventMonitor {
            NSEvent.removeMonitor(monitor)
            flagsEventMonitor = nil
        }
    }

    private func setupKeyMonitor() {
        // Remove existing monitors
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
        if let monitor = flagsEventMonitor {
            NSEvent.removeMonitor(monitor)
            flagsEventMonitor = nil
        }

        // Monitor for regular key presses
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let target = listeningFor else { return event }

            // ESC cancels
            if event.keyCode == 0x35 {  // ESC
                stopListening()
                return nil
            }

            let keyCode = event.keyCode
            let keyCodeHex = String(format: "0x%02X", keyCode)

            // Get display string for the key
            let keyString = getKeyDisplayString(event: event, keyCode: keyCode)

            // Apply the keybind
            applyKeybind(target: target, keyCode: keyCodeHex, letter: keyString)
            stopListening()
            return nil
        }

        // Monitor for modifier keys (Control, Option, Command, Shift)
        flagsEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            guard let target = listeningFor else { return event }

            let flags = event.modifierFlags
            var keyCode: UInt16? = nil
            var keyString: String? = nil

            // Detect which modifier was pressed (check the key that changed)
            if flags.contains(.control) && event.keyCode == 0x3B {
                keyCode = 0x3B
                keyString = "⌃"
            } else if flags.contains(.option) && event.keyCode == 0x3A {
                keyCode = 0x3A
                keyString = "⌥"
            } else if flags.contains(.command) && event.keyCode == 0x37 {
                keyCode = 0x37
                keyString = "⌘"
            } else if flags.contains(.shift) && event.keyCode == 0x38 {
                keyCode = 0x38
                keyString = "⇧"
            }
            // Right-side modifiers
            else if flags.contains(.control) && event.keyCode == 0x3E {
                keyCode = 0x3E
                keyString = "⌃"
            } else if flags.contains(.option) && event.keyCode == 0x3D {
                keyCode = 0x3D
                keyString = "⌥"
            } else if flags.contains(.command) && event.keyCode == 0x36 {
                keyCode = 0x36
                keyString = "⌘"
            } else if flags.contains(.shift) && event.keyCode == 0x3C {
                keyCode = 0x3C
                keyString = "⇧"
            }

            if let keyCode = keyCode, let keyString = keyString {
                let keyCodeHex = String(format: "0x%02X", keyCode)
                applyKeybind(target: target, keyCode: keyCodeHex, letter: keyString)
                stopListening()
            }

            return event
        }
    }

    private func applyKeybind(target: KeybindTarget, keyCode: String, letter: String) {
        switch target {
        case .superKey:
            stratagemManager.updateSuperKey(keyCode: keyCode, letter: letter)
        case .comboKey:
            stratagemManager.updateComboKey(keyCode: keyCode, letter: letter)
        case .loadoutKey:
            stratagemManager.updateLoadoutKey(keyCode: keyCode, letter: letter)
        case .directional(let direction):
            stratagemManager.updateDirectionalKey(direction, keyCode: keyCode, letter: letter)
        }
    }

    private func getKeyDisplayString(event: NSEvent, keyCode: UInt16) -> String {
        // Handle special keys
        switch keyCode {
        case 0x7E: return "↑"
        case 0x7D: return "↓"
        case 0x7B: return "←"
        case 0x7C: return "→"
        case 0x31: return "Space"
        case 0x24: return "↵"
        case 0x30: return "Tab"
        case 0x33: return "⌫"
        case 0x35: return "ESC"
        case 0x3B: return "⌃"  // Control
        case 0x3A: return "⌥"  // Option
        case 0x37: return "⌘"  // Command
        case 0x38: return "⇧"  // Shift
        default:
            return event.charactersIgnoringModifiers?.uppercased() ?? "?"
        }
    }
}

// MARK: - Loadouts Tab

struct LoadoutsTabView: View {
    @ObservedObject var stratagemManager: StratagemManager
    @State private var loadoutToDelete: Loadout? = nil
    @State private var showDeleteConfirmation = false
    @State private var importMessage: String? = nil
    @State private var showImportMessage = false
    @State private var editingLoadoutId: UUID? = nil
    @State private var editingName: String = ""
    @FocusState private var focusedLoadoutId: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Manage your saved stratagem loadouts. Click a loadout in the menu bar to switch.")
                .font(.caption)
                .foregroundColor(.secondary)

            if stratagemManager.loadouts.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "tray")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("No loadouts saved")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    Text("Use \"Save Loadout...\" from the menu bar to create one.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(stratagemManager.loadouts) { loadout in
                        HStack(spacing: 12) {
                            // Active indicator
                            if stratagemManager.activeLoadoutId == loadout.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .frame(width: 20)
                            } else {
                                Color.clear
                                    .frame(width: 20, height: 20)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                if editingLoadoutId == loadout.id {
                                    TextField("Name", text: $editingName)
                                        .focused($focusedLoadoutId, equals: loadout.id)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(maxWidth: 150)
                                        .onSubmit {
                                            stratagemManager.renameLoadout(id: loadout.id, to: editingName)
                                            editingLoadoutId = nil
                                        }
                                        .onExitCommand {
                                            editingLoadoutId = nil
                                        }
                                        .onAppear {
                                            focusedLoadoutId = loadout.id
                                        }
                                } else {
                                    Text(loadout.name)
                                        .fontWeight(.medium)
                                        .onTapGesture {
                                            editingName = loadout.name
                                            editingLoadoutId = loadout.id
                                        }
                                }
                                Text(loadout.equippedStratagems.prefix(4).joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            // Load button
                            Button("Load") {
                                stratagemManager.loadLoadout(id: loadout.id)
                            }
                            .disabled(stratagemManager.activeLoadoutId == loadout.id)

                            // Export single loadout button
                            Button(action: {
                                exportLoadouts([loadout])
                            }) {
                                Image(systemName: "square.and.arrow.up")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)
                            .help("Export this loadout")

                            // Delete button
                            Button(action: {
                                loadoutToDelete = loadout
                                showDeleteConfirmation = true
                            }) {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            // Export/Import buttons at bottom
            HStack {
                Button("Import...") {
                    importLoadouts()
                }

                if !stratagemManager.loadouts.isEmpty {
                    Button("Export All...") {
                        exportLoadouts(stratagemManager.loadouts)
                    }
                }

                Spacer()
            }
        }
        .padding()
        .alert("Delete Loadout?", isPresented: $showDeleteConfirmation, presenting: loadoutToDelete) { loadout in
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                stratagemManager.deleteLoadout(id: loadout.id)
            }
        } message: { loadout in
            Text("Are you sure you want to delete \"\(loadout.name)\"? This cannot be undone.")
        }
        .alert("Import Complete", isPresented: $showImportMessage) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(importMessage ?? "")
        }
    }

    private func exportLoadouts(_ loadouts: [Loadout]) {
        guard let data = stratagemManager.exportLoadouts(loadouts) else {
            return
        }

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.hellpadLoadout]
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false
        savePanel.nameFieldStringValue = loadouts.count == 1
            ? "\(loadouts[0].name).hellpad"
            : "HellPad_Loadouts.hellpad"
        savePanel.title = "Export Loadouts"
        savePanel.message = "Choose where to save your loadout(s)"

        if savePanel.runModal() == .OK, let url = savePanel.url {
            do {
                try data.write(to: url)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Export Failed"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    private func importLoadouts() {
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [.hellpadLoadout]
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false
        openPanel.canChooseFiles = true
        openPanel.title = "Import Loadouts"
        openPanel.message = "Select a .hellpad file to import"

        if openPanel.runModal() == .OK, let url = openPanel.url {
            do {
                // Safety check: reject files larger than 10MB
                let resources = try url.resourceValues(forKeys: [.fileSizeKey])
                if let fileSize = resources.fileSize, fileSize > 10_000_000 {
                    throw NSError(domain: "com.hellpad", code: 1, userInfo: [NSLocalizedDescriptionKey: "File is too large to import."])
                }

                let data = try Data(contentsOf: url)
                if let count = stratagemManager.importLoadouts(from: data) {
                    importMessage = "Successfully imported \(count) loadout\(count == 1 ? "" : "s")."
                    showImportMessage = true
                } else {
                    let alert = NSAlert()
                    alert.messageText = "Import Failed"
                    alert.informativeText = "The file could not be read. Make sure it's a valid HellPad loadout file."
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "Import Failed"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }
}

// MARK: - Data Tab

struct DataTabView: View {
    @ObservedObject var controller: StratagemDataController
    let stratagemCount: Int
    @State private var confirmRevert = false
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("HellPad checks GitHub once at startup for new versions of the app and of the stratagem data. Applying an update, revert or reset relaunches the app.")
                .font(.caption)
                .foregroundColor(.secondary)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("HellPad").foregroundColor(.secondary)
                    HStack {
                        Text("v\(HBConstants.appVersion)" + (controller.appCheckResult.isEmpty ? "" : " · \(controller.appCheckResult)"))
                        if let update = controller.availableAppUpdate {
                            AppUpdateButton(update: update, controller: controller)
                        }
                    }
                }
                GridRow {
                    Text("Stratagem data").foregroundColor(.secondary)
                    Text("\(label(controller.installedVersion)) · \(stratagemCount) stratagems")
                }
                GridRow {
                    Text("Bundled with app").foregroundColor(.secondary)
                    Text(controller.bundledVersion.description)
                }
                GridRow {
                    Text("Previous").foregroundColor(.secondary)
                    Text(label(controller.previousVersion) + (controller.previousIsBundle ? " (bundled)" : ""))
                }
            }
            .font(.system(size: 12))

            HStack {
                Button("Check Now") {
                    Task {
                        async let app = controller.checkForAppUpdate()
                        async let data = controller.checkForUpdate()
                        _ = await (app, data)
                    }
                }
                if let release = controller.availableRelease {
                    Button("Update to \(release.version.description)") {
                        Task { try? await controller.applyUpdate(release) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(controller.isBusy)

            if !controller.status.isEmpty {
                Text(controller.status)
                    .font(.caption)
                    .foregroundColor(controller.status.hasPrefix("Update failed") || controller.status.hasPrefix("Check failed") ? .red : .secondary)
            }

            if let release = controller.availableRelease {
                ScrollView {
                    Text(release.displayNotes)
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .padding(8)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(6)
            }

            Divider()

            HStack {
                Button("Revert to Previous…") { confirmRevert = true }
                    .disabled(controller.previousVersion == nil)
                Button("Reset to Bundled…") { confirmReset = true }
                    .disabled(controller.installedVersion == controller.bundledVersion)
            }
            .disabled(controller.isBusy)

            Spacer()
        }
        .padding()
        .alert("Revert to \(label(controller.previousVersion))?", isPresented: $confirmRevert) {
            Button("Cancel", role: .cancel) {}
            Button("Revert & Relaunch") {
                Task { try? await controller.revertToPrevious() }
            }
        } message: {
            Text("HellPad will reinstall the previous stratagem data and relaunch.")
        }
        .alert("Reset to bundled \(controller.bundledVersion.description)?", isPresented: $confirmReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset & Relaunch") {
                Task { try? await controller.resetToBundled() }
            }
        } message: {
            Text("HellPad will reinstall the stratagem data that shipped with this version and relaunch. The current data stays available under \"Previous\".")
        }
    }

    private func label(_ version: DataVersion?) -> String {
        version?.description ?? "—"
    }
}

// MARK: - App Update Button

/// installs a newer HellPad in place, or opens the download page where that isn't possible
struct AppUpdateButton: View {
    let update: AppUpdate
    @ObservedObject var controller: StratagemDataController
    var onOpenPage: () -> Void = {}

    var body: some View {
        if controller.canInstall(update) {
            Button("Update HellPad") {
                Task { try? await controller.applyAppUpdate(update) }
            }
            .disabled(controller.isBusy)
        } else {
            Button("Download HellPad") {
                NSWorkspace.shared.open(HBConstants.AppRelease.downloadPage)
                onOpenPage()
            }
            .disabled(controller.isBusy)
        }
    }
}

// MARK: - Keybind Button

struct KeybindButton: View {
    let label: String
    let isListening: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 14, weight: .medium, design: .monospaced))
                .frame(width: 44, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isListening ? Color.accentColor.opacity(0.3) : Color(NSColor.controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isListening ? Color.accentColor : Color.gray.opacity(0.3), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RunningApp {
    let name: String
    let icon: NSImage?
}
