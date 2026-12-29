import AppKit
import MiniBrainCore
import SwiftUI
#if canImport(KeyboardShortcuts)
import KeyboardShortcuts
#endif

public struct SettingsView: View {
    @Bindable var preferences: AppPreferences
    @Bindable var navigation: SettingsNavigation
    let shortcuts: ShortcutSettings
    let types: TypesSettings?
    let storage: StorageSettings?
    let onDockModeChange: () -> Void
    let onRecognizedTextVisibilityChange: () -> Void
    let clearRecognizedText: () throws -> Int
    let onPositionChange: () -> Void
    let about: AboutInfo?
    let localAPI: LocalAPIController?
    let reveal: (URL) -> Void
    let sync: SyncController?

    public init(preferences: AppPreferences, navigation: SettingsNavigation, shortcuts: ShortcutSettings,
                types: TypesSettings?, storage: StorageSettings?,
                onDockModeChange: @escaping () -> Void = {},
                onRecognizedTextVisibilityChange: @escaping () -> Void = {},
                clearRecognizedText: @escaping () throws -> Int = { 0 },
                onPositionChange: @escaping () -> Void,
                about: AboutInfo? = nil,
                localAPI: LocalAPIController? = nil,
                sync: SyncController? = nil,
                reveal: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }) {
        self.about = about
        self.localAPI = localAPI
        self.sync = sync
        self.reveal = reveal
        self.preferences = preferences
        self.navigation = navigation
        self.shortcuts = shortcuts
        self.types = types
        self.storage = storage
        self.onDockModeChange = onDockModeChange
        self.onRecognizedTextVisibilityChange = onRecognizedTextVisibilityChange
        self.clearRecognizedText = clearRecognizedText
        self.onPositionChange = onPositionChange
    }

    public var body: some View {
        TabView(selection: $navigation.tab) {
            GeneralSettingsTab(preferences: preferences, onPositionChange: onPositionChange,
                               onDockModeChange: onDockModeChange,
                               onRecognizedTextVisibilityChange: onRecognizedTextVisibilityChange,
                               clearRecognizedText: clearRecognizedText)
                .tabItem { Label { Text("General") } icon: { Icon(.settings, size: 18) } }
                .tag(SettingsNavigation.Tab.general)
            ShortcutsSettingsTab(shortcuts: shortcuts)
                .tabItem { Label { Text("Shortcuts") } icon: { Icon(.keyboard, size: 18) } }
                .tag(SettingsNavigation.Tab.shortcuts)
            Group {
                if let types { TypesSettingsTab(model: types) } else { unavailable }
            }
            .tabItem { Label { Text("Kinds") } icon: { Icon(.layers, size: 18) } }
            .tag(SettingsNavigation.Tab.types)
            Group {
                if let storage { StorageSettingsTab(storage: storage) } else { unavailable }
            }
            .tabItem { Label { Text("Storage") } icon: { Icon(.hardDrive, size: 18) } }
            .tag(SettingsNavigation.Tab.storage)
            Group {
                if let sync { SyncSettingsTab(controller: sync) } else { unavailable }
            }
            .tabItem { Label { Text("Sync") } icon: { Icon(.refreshCw, size: 18) } }
            .tag(SettingsNavigation.Tab.sync)
            Group {
                if let localAPI { LocalAPISettingsTab(controller: localAPI, reveal: reveal) } else { unavailable }
            }
            .tabItem { Label { Text("API") } icon: { Icon(.globe, size: 18) } }
            .tag(SettingsNavigation.Tab.api)
            AboutSettingsTab(info: about ?? .current(dataDirectory: nil), reveal: reveal)
                .tabItem { Label { Text("About") } icon: { Icon(.brain, size: 18) } }
                .tag(SettingsNavigation.Tab.about)
        }
        .frame(minWidth: AppController.settingsMinSize.width, maxWidth: .infinity, minHeight: AppController.settingsMinSize.height, maxHeight: .infinity)
        .tint(Theme.accent)
    }

    private var unavailable: some View {
        Text("Library couldn't be opened.").foregroundStyle(.secondary).padding(40)
    }
}

// MARK: - Types

struct TypesSettingsTab: View {
    @Bindable var model: TypesSettings

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                List(selection: Binding(get: { model.selectedID }, set: { model.select($0) })) {
                    ForEach(model.types) { type in
                        Label { Text(type.name) } icon: { Icon(.layers, size: 14) }.tag(type.id as String?)
                    }
                }
                .listStyle(.bordered)
                HStack(spacing: 0) {
                    Button { model.addType() } label: { Icon(.plus, size: 14).frame(width: 24, height: 20) }
                        .help("New kind")
                    Button { model.deleteSelected() } label: { Icon(.minus, size: 14).frame(width: 24, height: 20) }
                        .disabled(model.selectedID == nil)
                        .help("Delete kind")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(4)
            }
            .frame(width: 180)
            .frame(maxHeight: .infinity)
            .padding(16)

            Group {
                if model.draft != nil {
                    editor
                } else {
                    ContentUnavailableView {
                        Label { Text("No Custom Kinds") } icon: { Icon(.layers, size: 28) }
                    } description: {
                        Text("Create kinds like “Products” with your own fields. Hold ⇧ while dropping to save as one.")
                    } actions: {
                        Button("New Kind") { model.addType() }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onDisappear { model.commit() }
    }

    private var editor: some View {
        Form {
            Section {
                TextField("Kind Name", text: Binding(get: { model.draft?.name ?? "" }, set: { model.draft?.name = $0 }))
                    .onSubmit { model.commit() }
                if let error = model.error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            Section {
                if let fields = model.draft?.fields, !fields.isEmpty {
                    ForEach(Array(fields.enumerated()), id: \.element.id) { index, field in
                        fieldRow(field, index: index, count: fields.count)
                    }
                } else {
                    Text("No fields yet.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Fields")
            } footer: {
                HStack {
                    Menu("Add Field") {
                        ForEach(FieldKind.allCases, id: \.self) { kind in
                            Button(kind.title) { model.addField(kind) }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Text("Press Return to save a name.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let csv = model.csv, let name = model.types.first(where: { $0.id == model.selectedID })?.name {
                Section {
                    HStack {
                        Button("Import CSV…") { model.commit(); csv.chooseAndPreview(typeName: name) }
                        Button("Export CSV…") { model.commit(); csv.chooseAndExport(typeName: name) }
                        Spacer()
                    }
                    if let message = csv.message {
                        Text(message).font(.caption).foregroundStyle(csv.isError ? .orange : .secondary)
                    }
                } header: {
                    Text("CSV")
                } footer: {
                    Text("One row per item. Columns: title, url, text, note, tags, image (file path) and this kind's field names. A Link field is the url.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .sheet(item: Binding(get: { csv.pending.map(PendingBox.init) }, set: { if $0 == nil { csv.cancel() } })) { box in
                    CSVImportPreview(pending: box.pending, onImport: { csv.confirm() }, onCancel: { csv.cancel() })
                }
            }
        }
        .formStyle(.grouped)
    }

    private func fieldRow(_ field: FieldDefinition, index: Int, count: Int) -> some View {
        HStack(spacing: 8) {
            TextField("Field name", text: Binding(
                get: { model.draft?.fields.first { $0.id == field.id }?.name ?? "" },
                set: { new in
                    if let i = model.draft?.fields.firstIndex(where: { $0.id == field.id }) { model.draft?.fields[i].name = new }
                }))
                .labelsHidden()
                .onSubmit { model.commit() }
            Picker("Kind", selection: Binding(get: { field.kind }, set: { model.setKind($0, for: field.id) })) {
                ForEach(FieldKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Button { model.moveField(field.id, by: -1) } label: { Icon(.chevronDown, size: 13).rotationEffect(.degrees(180)) }
                .disabled(index == 0)
            Button { model.moveField(field.id, by: 1) } label: { Icon(.chevronDown, size: 13) }
                .disabled(index == count - 1)
            Button(role: .destructive) { model.removeField(field.id) } label: { Icon(.trash, size: 13) }
        }
        .buttonStyle(.borderless)
    }
}

/// Identifiable wrapper for the CSV preview sheet.
struct PendingBox: Identifiable {
    let pending: CSVTransfer.Pending
    var id: String { pending.fileName + "\(pending.report.totalRows)" }
}

// MARK: - General

struct GeneralSettingsTab: View {
    @Bindable var preferences: AppPreferences
    let onPositionChange: () -> Void
    var onDockModeChange: () -> Void = {}
    var onRecognizedTextVisibilityChange: () -> Void = {}
    var clearRecognizedText: () throws -> Int = { 0 }
    private func removeRecognizedText() {
        do {
            let n = try clearRecognizedText()
            clearMessage = n == 0 ? "No saved images had recognized text." : "Removed text from \(n) image\(n == 1 ? "" : "s")."
        } catch {
            clearMessage = error.localizedDescription
        }
    }
    @State private var clearMessage: String?

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $preferences.appearance) {
                    ForEach(AppAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Accent") {
                    AccentPicker(selection: $preferences.accentColor)
                }
            }
            Section("App") {
                Picker("Show in Dock", selection: $preferences.dockMode) {
                    ForEach(DockMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Section("Drop Box") {
                Toggle("Show drop box when dragging anything", isOn: $preferences.autoShowOnDrag)
                Toggle("Auto Tags", isOn: $preferences.autoTag)
                Text(OpenRouterDecisionScorer.loadKey() == nil
                     ? "Auto Tags use on-device AI. Add an OpenRouter key in ~/.config/openrouter/api-key to also score tags with raven-1."
                     : "Auto Tags use on-device AI, then send item text to OpenRouter (raven-1) and add only tags scored above 80%.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Optimize images to WebP", isOn: $preferences.optimizeImages)
                    .help("Saved images and link previews are re-encoded as WebP when that makes them smaller. Animated GIFs are kept as they are.")
                    .help("Suggest tags with on-device AI for each new item. In the drop box: ← Off, → On, Return toggles.")
                LabeledContent("Position") {
                    HStack(alignment: .center, spacing: 14) {
                        PositionPicker(selection: $preferences.dropBoxPosition)
                        Text(preferences.dropBoxPosition.title)
                            .foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                    }
                }
                Text("The drop box always opens here, on the screen with the pointer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ExcludedAppsSection(preferences: preferences)
            Section {
                Toggle("Fetch previews for links", isOn: $preferences.linkPreviews)
            } header: {
                Text("Links")
            } footer: {
                Text("Downloads each saved page’s preview image and title. This is the only feature that uses the internet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Recognize text in images", isOn: $preferences.ocrEnabled)
                Toggle("Show recognized text in library", isOn: $preferences.showRecognizedText)
                HStack {
                    if let clearMessage {
                        Text(clearMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove Recognized Text") { removeRecognizedText() }
                }
            } header: {
                Text("Text Recognition (OCR)")
            } footer: {
                Text("Reads text inside images on this Mac so you can search for it. Turning it off stops new images from being read; existing text stays until you remove it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: preferences.dropBoxPosition) { onPositionChange() }
        .onChange(of: preferences.showRecognizedText) { onRecognizedTextVisibilityChange() }
        .onChange(of: preferences.dockMode) { onDockModeChange() }
        .onChange(of: preferences.appearance) { NSApp.appearance = preferences.appearance.nsAppearance }
    }
}

/// Row of swatches: Default, the nine json hues, and macOS.
struct AccentPicker: View {
    @Binding var selection: AccentChoice
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 7) {
            ForEach(AccentChoice.allCases, id: \.self) { choice in
                let selected = choice == selection
                Button { selection = choice } label: {
                    swatch(choice)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Theme.primary.opacity(selected ? 0.9 : 0), lineWidth: 2).padding(-3))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(choice.title)
                .accessibilityLabel("\(choice.title) accent")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func swatch(_ choice: AccentChoice) -> some View {
        switch choice {
        case .system:
            Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple, .red], center: .center))
        case .jsonDefault:
            // Split swatch: the json default differs between light and dark.
            Circle().fill(Color(nsColor: choice.nsColor(dark: false)))
                .overlay(Circle().trim(from: 0, to: 0.5).fill(Color(nsColor: choice.nsColor(dark: true))).rotationEffect(.degrees(-45)))
        default:
            Circle().fill(Color(nsColor: choice.nsColor(dark: scheme == .dark)))
        }
    }
}

/// 3×3 grid drawn like a screen; click a cell to choose the position.
struct PositionPicker: View {
    @Binding var selection: DropBoxPosition

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.quaternary)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.secondary.opacity(0.4)))
            .frame(width: 150, height: 96)
            .overlay {
                Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(0..<3, id: \.self) { row in
                        GridRow {
                            ForEach(0..<3, id: \.self) { column in
                                cell(DropBoxPosition.allCases[row * 3 + column])
                            }
                        }
                    }
                }
                .padding(6)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Drop box position")
    }

    func cell(_ position: DropBoxPosition) -> some View {
        let selected = position == selection
        return Button { selection = position } label: {
            RoundedRectangle(cornerRadius: 3)
                .fill(selected ? Theme.accent : Color.secondary.opacity(0.25))
                .frame(width: selected ? 30 : 22, height: selected ? 20 : 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(position.title)
        .accessibilityLabel(position.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(.snappy(duration: 0.15), value: selected)
    }
}

// MARK: - Shortcuts

struct ShortcutsSettingsTab: View {
    let shortcuts: ShortcutSettings

    var body: some View {
        Form {
            Section {
                ForEach(Hotkey.allCases, id: \.self) { hotkey in
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(hotkey.title) { recorder(for: hotkey) }
                        if let error = shortcuts.errors[hotkey] {
                            Text(error).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            } footer: {
                Text("Click a shortcut, then press the new keys. Use ⌘, ⌥ or ⌃. Esc cancels, Delete clears.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if shortcuts.supportsCustomCombos {
                HStack {
                    Spacer()
                    Button("Restore Defaults") { shortcuts.resetToDefaults() }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    func recorder(for hotkey: Hotkey) -> some View {
        #if canImport(KeyboardShortcuts)
        KeyboardShortcuts.Recorder(for: hotkey.shortcutName)
        #else
        ShortcutRecorderField(
            combo: shortcuts.combo(for: hotkey),
            onRecord: { shortcuts.set($0, for: hotkey) },
            onRecordingChange: { shortcuts.setRecording($0) })
        #endif
    }
}

/// Click-to-record shortcut field (used when KeyboardShortcuts isn't built in).
struct ShortcutRecorderField: View {
    let combo: KeyCombo?
    let onRecord: (KeyCombo?) -> Void
    let onRecordingChange: (Bool) -> Void
    @State private var recording = false
    @State private var monitor: Any?
    @State private var shake = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                Text(recording ? "Press shortcut…" : (combo?.displayString ?? "Record Shortcut"))
                    .monospacedDigit()
                    .frame(minWidth: 130)
                    .foregroundStyle(recording ? Theme.accent : (combo == nil ? .secondary : .primary))
            }
            .offset(x: shake ? -4 : 0)
            if combo != nil, !recording {
                Button { onRecord(nil) } label: { Icon(.circleX) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Clear shortcut")
            }
        }
        .onDisappear(perform: stop)
    }

    func toggle() { recording ? stop() : start() }

    func start() {
        recording = true
        onRecordingChange(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch ShortcutRecording.interpret(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            case .cancel: stop()
            case .clear: onRecord(nil); stop()
            case .record(let combo): onRecord(combo); stop()
            case .invalid:
                NSSound.beep()
                withAnimation(.spring(response: 0.15, dampingFraction: 0.2)) { shake.toggle() }
                withAnimation(.spring.delay(0.15)) { shake = false }
            }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { onRecordingChange(false) }
        recording = false
    }
}

// MARK: - Storage

struct StorageSettingsTab: View {
    let storage: StorageSettings

    var body: some View {
        Form {
            Section("Library Location") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(storage.path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text("\(storage.itemCount) items · \(storage.sizeDescription)\(storage.isDefaultLocation ? " · Default location" : "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Reveal in Finder") { storage.revealInFinder() }
                    Spacer()
                    if !storage.isDefaultLocation {
                        Button("Use Default") { storage.resetToDefault() }
                    }
                    Button("Change…") { storage.chooseNewLocation() }
                }
                .disabled(storage.isOverriddenByEnvironment)
                if storage.isOverriddenByEnvironment {
                    Text("Set by MINIBRAIN_DATA_DIR; unset it to change here.").font(.caption).foregroundStyle(.secondary)
                }
                if let message = storage.message {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
            }
            Section("Diagnostics") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(storage.logsDirectory.path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text("Captures, background jobs, errors and freezes. No item contents.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Show Logs in Finder") { storage.revealLogs() }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { storage.refresh() }
    }
}
