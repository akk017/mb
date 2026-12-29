import AppKit
import MiniBrainCore
import SwiftUI
#if canImport(KeyboardShortcuts)
import KeyboardShortcuts
#endif

/// Long-lived services for the running app.
public struct AppEnvironment: Sendable {
    public let paths: AppPaths
    public let database: AppDatabase
    public let blobs: BlobStore
    public let repository: ItemRepository
    public let capture: CaptureService
    public let search: any SearchProviding
    public let worker: EnrichmentWorker
    public let customTypes: CustomTypeRepository

    /// Real on-disk environment under Application Support/MiniBrain.
    public static func live(baseDirectory: URL? = nil) throws -> AppEnvironment {
        let paths = try AppPaths(baseDirectory: baseDirectory).ensureDirectories()
        let database = try AppDatabase.open(at: paths.databaseURL)
        let clock = SystemClock()
        let blobs = BlobStore(directory: paths.blobsDirectory)
        let repository = ItemRepository(database: database, clock: clock)
        let services = LocalAIServices.make()
        let ocrEnabled: @Sendable () -> Bool = { AppPreferences.isOCREnabled() }
        let decisionTags: @Sendable () -> Bool = { AppPreferences.areDecisionTagsEnabled() }
        let worker = EnrichmentWorker(
            database: database, blobs: blobs, clock: clock,
            processors: EnrichmentPipeline.processors(
                services: services, ocrEnabled: ocrEnabled,
                linkPreviewsEnabled: { AppPreferences.areLinkPreviewsEnabled() },
                autoTagEnabled: { AppPreferences.isAutoTagEnabled() },
                optimizeImages: { AppPreferences.isImageOptimizationEnabled() })
                + [AutoTagProcessor(database: database, scorer: OpenRouterDecisionScorer(),
                                    embedder: services.embedder, isEnabled: decisionTags)])
        let capture = CaptureService(
            database: database, blobs: blobs, clock: clock, notifier: worker,
            isKindEnabled: { kind in
                switch kind {
                case .ocr: ocrEnabled()
                case .aiTags, .imageTags: AppPreferences.isAutoTagEnabled()
                case .autoTags: decisionTags()
                case .optimizeImage: AppPreferences.isImageOptimizationEnabled()
                default: true
                }
            })
        // Links saved before link previews existed get one fetch attempt.
        let now = clock.now
        _ = try? database.writer.write { db in
            try EnrichmentQueue.backfill(.linkPreview, forType: .link, now: now, in: db)
            // Auto Tags for items saved before them (once per item, slowest last).
            if decisionTags() {
                for type in ItemType.allCases { try EnrichmentQueue.backfill(.autoTags, forType: type, now: now, in: db) }
                try EnrichmentQueue.rearmFailed(.autoTags, now: now, in: db)
            }
            // Convert images already in the library to WebP (once per item).
            if AppPreferences.isImageOptimizationEnabled() {
                try EnrichmentQueue.backfill(.optimizeImage, forType: .image, now: now, in: db)
                try EnrichmentQueue.backfill(.optimizeImage, forType: .link, now: now, in: db)
            }
        }
        let customTypes = CustomTypeRepository(database: database, clock: clock)
        let parser = QueryParser(customTypeExists: { customTypes.exists(named: $0) }, customFieldExists: { customTypes.fieldExists(named: $0) })
        let search = SmartSearch(
            database: database, embedder: services.embedder, translator: services.translator, parser: parser)
        return AppEnvironment(
            paths: paths, database: database, blobs: blobs, repository: repository,
            capture: capture, search: search, worker: worker, customTypes: customTypes)
    }
}

/// Owns windows and wires hotkeys/state. Acts as the app delegate.
@MainActor
public final class AppController: NSObject, NSApplicationDelegate, WindowPresenting, NSWindowDelegate {
    public let state = AppState()
    public let preferences = AppPreferences()
    private var settingsWindow: NSWindow?
    private let settingsNavigation = SettingsNavigation()
    private var shortcutSettings: ShortcutSettings?
    public private(set) var environment: AppEnvironment?
    public private(set) var startupError: String?
    private var registrar: (any HotkeyRegistering)?
    private var dropBoxPanel: DropBoxPanel?
    private var libraryWindow: NSWindow?
    private var libraryModel: LibraryViewModel?
    private var dropBoxModel: DropBoxViewModel?
    private var dragMonitor: SystemDragMonitor?
    private var autoShow: DropBoxAutoShow?
    private let watchdog = MainThreadWatchdog()
    private var localAPI: LocalAPIController?
    private var syncController: SyncController?
    private var liveSync: LiveSync?

    public override init() { super.init() }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Log.shared.configure()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        Log.shared.info("MiniBrain \(version) launched (macOS \(ProcessInfo.processInfo.operatingSystemVersionString))")
        watchdog.start()
        NSApp.setActivationPolicy(preferences.dockMode == .always ? .regular : .accessory)
        NSApp.appearance = preferences.appearance.nsAppearance
        Theme.accentChoice = preferences.accentColor
        if Bundle.main.bundleURL.pathExtension != "app",
           let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") ?? Self.devIconURL {
            NSApp.applicationIconImage = NSImage(contentsOf: url)
        }
        do {
            // MINIBRAIN_DATA_DIR env > Settings location > Application Support.
            let env = try AppEnvironment.live(baseDirectory: AppPreferences.libraryBaseDirectory())
            environment = env
            Log.shared.info("Library at \(env.paths.baseDirectory.path)")
            // Kinds: each kind's Link field becomes the item URL (backup first).
            KindMigration.run(database: env.database, customTypes: env.customTypes,
                              backupDirectory: env.paths.baseDirectory.appendingPathComponent("backups"))
            // Items in Trash > 30 days are deleted, files included.
            if let n = try? env.repository.purgeTrash(blobs: env.blobs), n > 0 {
                Log.shared.info("purged \(n) item(s) trashed over 30 days ago")
            }
            // Previews, titles and tags arrive after the save: refresh the
            // library as each background job finishes (coalesced).
            let onJobFinished: @Sendable (String, EnrichmentKind, Bool) -> Void = { [weak self] _, _, _ in
                Task { @MainActor in self?.libraryModel?.scheduleRefresh() }
            }
            Task {
                await env.worker.setOnJobFinished(onJobFinished)
                do { try await env.worker.start() } catch {
                    Log.shared.error("Enrichment worker failed to start: \(error)", "enrichment")
                }
            }
            startLocalAPI()
            startLiveSync(env)
        } catch {
            startupError = error.localizedDescription
            Log.shared.error("Startup failed: \(error)")
        }
        state.presenter = self
        let registrar = HotkeyRegistrarFactory.make()
        state.bindHotkeys(registrar) { [preferences] in preferences.shortcut(for: $0) }
        self.registrar = registrar
        shortcutSettings = ShortcutSettings(preferences: preferences, registrar: registrar)
        startDragAutoShow()
        if ProcessInfo.processInfo.environment["MINIBRAIN_OPEN_SETTINGS"] != nil { showSettings() } // dev aid
    }

    static func makeCSVTransfer(_ env: AppEnvironment) -> CSVTransfer {
        let items = ItemInputService(capture: env.capture, repository: env.repository, customTypes: env.customTypes,
                                     optimizeImages: { AppPreferences.isImageOptimizationEnabled() })
        let types = env.customTypes
        return CSVTransfer(
            importer: CSVImporter(items: items),
            exporter: CSVExporter(repository: env.repository, customTypes: env.customTypes, blobs: env.blobs),
            search: SearchService(database: env.database, parser: QueryParser(customTypeExists: { types.exists(named: $0) }, customFieldExists: { types.fieldExists(named: $0) })))
    }

    /// Shares changes with the other devices while the app runs.
    private func startLiveSync(_ env: AppEnvironment) {
        let refresh: @Sendable () -> Void = { [weak self] in
            // New items arrive with an embedding job; refresh the library.
            env.worker.enrichmentJobsAvailable()
            Task { @MainActor in self?.libraryModel?.scheduleRefresh() }
        }
        let live = LiveSync.app(
            paths: env.paths, database: env.database, device: Host.current().localizedName ?? "Mac",
            isAllowed: AppPreferences.isLiveSyncAllowed(for: env.paths.baseDirectory), onChange: refresh,
            onStatus: { [weak self] status in Task { @MainActor in self?.syncController?.live = status } })
        let reconnect: @Sendable () -> Void = { Task { await live.start() } }
        liveSync = live
        syncController = SyncController(paths: env.paths, onKeyChanged: reconnect) {
            refresh()
            Task { await live.localChanged() }
        }
        // A connection doesn't survive sleep.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in reconnect() }
        reconnect()
    }

    /// Local HTTP API for scripts (Settings › API; off by default).
    private func startLocalAPI() {
        let controller = LocalAPIController(preferences: preferences) { [weak self] token in
            guard let self, let env = self.environment else { return nil }
            let types = env.customTypes
            let refresh: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in self?.libraryModel?.scheduleRefresh() }
            }
            return LocalAPI(
                capture: env.capture, repository: env.repository, customTypes: types,
                search: SearchService(database: env.database, parser: QueryParser(customTypeExists: { types.exists(named: $0) }, customFieldExists: { types.fieldExists(named: $0) })),
                token: token, onChange: refresh,
                optimizeImages: { AppPreferences.isImageOptimizationEnabled() })
        }
        localAPI = controller
        controller.apply()
    }

    /// Pops the drop box up whenever a drag starts anywhere on the system.
    private func startDragAutoShow() {
        let autoShow = DropBoxAutoShow(
            appState: state,
            isEnabled: { [preferences] in
                guard preferences.autoShowOnDrag else { return false }
                if let app = preferences.dropExclusions.currentBlockingApp() {
                    Log.shared.info("drag pop-up skipped: \(app.name) is excluded", "dropbox")
                    return false
                }
                return true
            },
            dropState: { [weak self] in self?.dropBoxModel?.state })
        let monitor = SystemDragMonitor()
        monitor.watcher.onDragStart = { [weak autoShow] in autoShow?.dragStarted() }
        monitor.watcher.onDragEnd = { [weak autoShow] in autoShow?.dragEnded() }
        monitor.start()
        self.autoShow = autoShow
        self.dragMonitor = monitor
    }

    /// Below 680 the seven tabs don't fit and macOS moves them into a "»" menu.
    static let settingsMinSize = NSSize(width: 720, height: 420)

    /// Resizable Settings window (min 600×420); its size and place are remembered.
    static func makeSettingsWindow(_ content: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: settingsMinSize),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "MiniBrain Settings"
        window.isReleasedWhenClosed = false
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = [.minSize] // content sets the minimum; the user sets the size
        window.contentViewController = controller
        window.contentMinSize = settingsMinSize
        window.setContentSize(settingsMinSize)
        window.center()
        window.setFrameAutosaveName("MiniBrainSettings")
        // The remembered size can be smaller than today's minimum.
        let size = window.contentRect(forFrameRect: window.frame).size
        if size.width < settingsMinSize.width || size.height < settingsMinSize.height {
            window.setContentSize(NSSize(width: max(size.width, settingsMinSize.width), height: max(size.height, settingsMinSize.height)))
        }
        return window
    }

    /// Clicking the Dock icon opens the Library.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { state.setLibraryVisible(true) }
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        Log.shared.info("MiniBrain quitting")
        localAPI?.stop()
        watchdog.stop()
        Log.shared.flush()
        registrar?.unregisterAll()
        dragMonitor?.stop()
        if let worker = environment?.worker { Task { await worker.stop() } }
        if let liveSync { Task { await liveSync.stop() } }
    }

    // MARK: WindowPresenting

    public func setDropBoxVisible(_ visible: Bool) {
        if visible {
            dropBoxModelRefreshed()
            makeDropBoxIfNeeded()?.show(at: preferences.dropBoxPosition, takeFocus: true)
        } else {
            dropBoxPanel?.orderOut(nil)
        }
    }

    public var isDropBoxOnActiveSpace: Bool {
        guard let panel = dropBoxPanel, panel.isVisible else { return true }
        guard panel.isOnActiveSpace else { return false }
        // Also "elsewhere" when it sits on a different display than the pointer.
        let mouse = NSEvent.mouseLocation
        guard let pointerScreen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else { return true }
        return panel.screen == pointerScreen
    }

    public func showDropBoxForDrag() {
        let panel = makeDropBoxIfNeeded()
        dropBoxModelRefreshed()
        panel?.show(at: preferences.dropBoxPosition, takeFocus: false)
    }

    private func dropBoxModelRefreshed() {
        _ = makeDropBoxIfNeeded()
        dropBoxModel?.refreshTypes()
        dropBoxModel?.autoTag = preferences.autoTag
    }

    private func makeDropBoxIfNeeded() -> DropBoxPanel? {
        guard let env = environment else { return nil }
        if dropBoxPanel == nil {
            let model = DropBoxViewModel(capturer: env.capture, customTypes: env.customTypes)
            model.autoTag = preferences.autoTag
            model.onAutoTagChange = { [weak self] on in self?.preferences.autoTag = on }
            model.onSaved = { [weak self] _ in Task { await self?.libraryModel?.refresh() } }
            model.onOpenSettings = { [weak self] in self?.showSettings(tab: .types) }
            let importer = Self.makeCSVTransfer(env).importer
            model.csvImport = { [weak self] file, typeName in
                let report = try importer.importCSV(
                    CSVTransfer.readText(file),
                    options: .init(type: typeName, baseDirectory: file.deletingLastPathComponent(), skipInvalid: true))
                if !report.imported.isEmpty { Task { await self?.libraryModel?.refresh() } }
                return report
            }
            dropBoxModel = model
            let panel = DropBoxPanel(content: ThemedRoot(preferences: preferences) { DropBoxView(model: model) })
            panel.anchor = preferences.dropBoxPosition
            panel.onPaste = { [weak model] in
                guard let model else { return }
                Task { await model.paste(NSPasteboard.general, chooseType: ShiftKey.isDown) }
            }
            panel.onOpenSettings = { [weak self] in self?.showSettings() }
            panel.onArrowKey = { [weak model] key in
                guard let model, !model.isAwaitingInput else { return false }
                switch key {
                case .left: model.setAutoTag(false)
                case .right: model.setAutoTag(true)
                case .enter: model.setAutoTag(!model.autoTag)
                }
                return true
            }
            panel.onEscape = { [weak self, weak model] in
                if model?.isAwaitingInput == true { model?.cancelChoice() } else { self?.state.setDropBoxVisible(false) }
            }
            dropBoxPanel = panel
        }
        return dropBoxPanel
    }

    public func setLibraryVisible(_ visible: Bool) {
        guard let env = environment else { return }
        if visible {
            if libraryWindow == nil {
                let model = LibraryViewModel(search: env.search, repository: env.repository, customTypes: env.customTypes)
                model.showsRecognizedText = preferences.showRecognizedText
                model.blobs = env.blobs
                model.itemEditor = ItemEditor(
                    database: env.database, blobs: env.blobs, notifier: env.worker,
                    optimizeImages: { AppPreferences.isImageOptimizationEnabled() })
                libraryModel = model
                let actions = ItemActions(
                    workspace: NSWorkspace.shared, pasteboard: NSPasteboard.general,
                    blobs: env.blobs, repository: env.repository)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 1320, height: 820),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                    backing: .buffered, defer: false)
                window.title = "MiniBrain"
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.isMovableByWindowBackground = false
                window.isReleasedWhenClosed = false
                let prefs = preferences
                window.contentViewController = NSHostingController(rootView: ThemedRoot(preferences: prefs) {
                    LibraryView(model: model, actions: actions, openSettings: { [weak self] in self?.showSettings() })
                })
                window.center()
                window.setFrameAutosaveName("MiniBrainLibrary")
                window.delegate = self
                libraryWindow = window
            }
            libraryWindow?.makeKeyAndOrderFront(nil)
            updateDockPresence()
            NSApp.activate()
            Task { await libraryModel?.refresh() }
        } else {
            libraryWindow?.orderOut(nil)
            updateDockPresence(closing: libraryWindow)
        }
    }

    /// The shortcut to display in the menu-bar menu for a hotkey (nil if cleared).
    public func menuShortcut(for hotkey: Hotkey) -> KeyboardShortcut? {
        #if canImport(KeyboardShortcuts)
        if let shortcut = KeyboardShortcuts.getShortcut(for: hotkey.shortcutName) {
            return KeyCombo(keyCode: UInt32(shortcut.carbonKeyCode), modifiers: shortcut.modifiers).swiftUIShortcut
        }
        return nil
        #else
        return preferences.shortcut(for: hotkey)?.swiftUIShortcut
        #endif
    }

    // MARK: Settings

    public func showSettings(tab: SettingsNavigation.Tab? = nil) {
        if let tab { settingsNavigation.tab = tab }
        if settingsWindow == nil, let shortcutSettings {
            let types = environment.map { env in
                let model = TypesSettings(repository: env.customTypes)
                let csv = Self.makeCSVTransfer(env)
                csv.onImported = { [weak self] in Task { await self?.libraryModel?.refresh() } }
                model.csv = csv
                model.onChange = { [weak self] in
                    self?.dropBoxModel?.refreshTypes()
                    Task { await self?.libraryModel?.refresh() }
                }
                return model
            }
            let storage = environment.map { env in
                StorageSettings(
                    paths: env.paths, database: env.database, repository: env.repository,
                    preferences: preferences,
                    hooks: .init(
                        chooseFolder: Self.chooseFolder, confirm: Self.confirm,
                        relaunch: { [weak self] in self?.relaunch() },
                        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) }))
            }
            let view = SettingsView(
                preferences: preferences, navigation: settingsNavigation, shortcuts: shortcutSettings,
                types: types, storage: storage,
                onDockModeChange: { [weak self] in self?.updateDockPresence() },
                onRecognizedTextVisibilityChange: { [weak self] in
                    guard let self else { return }
                    self.libraryModel?.showsRecognizedText = self.preferences.showRecognizedText
                },
                clearRecognizedText: { [weak self] in
                    guard let env = self?.environment else { return 0 }
                    let count = try env.repository.clearRecognizedText()
                    Task { await self?.libraryModel?.refresh() }
                    return count
                },
                onPositionChange: { [weak self] in
                    guard let self, let panel = self.dropBoxPanel, panel.isVisible else { return }
                    panel.reposition(self.preferences.dropBoxPosition)
                },
                about: AboutInfo.current(dataDirectory: environment?.paths.baseDirectory),
                localAPI: localAPI,
                sync: syncController)
            let prefs = preferences
            let window = Self.makeSettingsWindow(ThemedRoot(preferences: prefs) { view })
            window.delegate = self
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        updateDockPresence()
        NSApp.activate()
    }

    static func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a folder for your MiniBrain library"
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func confirm(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Change Library Location"
        alert.informativeText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Restarts the app (used after moving the library).
    func relaunch() {
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        } else if let executable = Bundle.main.executableURL {
            let process = Process()
            process.executableURL = executable
            try? process.run()
            NSApp.terminate(nil)
        }
    }

    /// Repo icon when running the bare binary during development.
    static var devIconURL: URL? {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/AppIcon.icns")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Dock icon per Settings › General › Show in Dock.
    public func updateDockPresence(closing: NSWindow? = nil) {
        let open = [libraryWindow, settingsWindow].contains { w in
            guard let w, w !== closing else { return false }
            return w.isVisible
        }
        let policy: NSApplication.ActivationPolicy = preferences.dockMode.showsInDock(windowOpen: open) ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
            if open { NSApp.activate() }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        let window = notification.object as? NSWindow
        DispatchQueue.main.async { [weak self] in self?.updateDockPresence(closing: window) }
        if (notification.object as? NSWindow) === libraryWindow { state.setLibraryVisible(false) }
    }
}

/// Menu bar dropdown.
public struct MenuBarContent: View {
    let controller: AppController

    public init(controller: AppController) { self.controller = controller }

    public var body: some View {
        // Shortcuts shown here follow Settings › Shortcuts.
        Button("Drop Box") { controller.state.handle(.toggleDropBox) }
            .keyboardShortcut(controller.menuShortcut(for: .toggleDropBox))
        Button("Library") { controller.state.setLibraryVisible(true) }
            .keyboardShortcut(controller.menuShortcut(for: .toggleLibrary))
        Toggle("Auto-tag Every Drop", isOn: Binding(
            get: { controller.preferences.autoTag },
            set: { controller.preferences.autoTag = $0 }))
        Divider()
        Button("Settings…") { controller.showSettings() }
            .keyboardShortcut(",")
        if let error = controller.startupError {
            Divider()
            Text("Error: \(error)")
        }
        Divider()
        Button("Quit MiniBrain") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
