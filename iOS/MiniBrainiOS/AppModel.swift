import Foundation
import MiniBrainCore
import Observation
import UIKit

/// The iPhone library: same database, files, capture, search and
/// background enrichment as the Mac app.
@MainActor
@Observable
final class AppModel {
    let paths: AppPaths
    let database: AppDatabase
    let repository: ItemRepository
    let blobs: BlobStore
    let capture: CaptureService
    let worker: EnrichmentWorker
    let search: SmartSearch
    let kinds: CustomTypeRepository

    var items: [Item] = []
    var tags: [String: [ItemTag]] = [:]
    var query = "" { didSet { scheduleReload() } }
    var error: String?
    private var reloadTask: Task<Void, Never>?

    // Sync (Settings › Sync)
    var isSyncing = false
    var syncStatus: String?
    var syncError: String?
    private(set) var live = LiveSync.Status.off
    private var liveSync: LiveSync?

    init() throws {
        paths = try AppPaths().ensureDirectories()
        database = try AppDatabase.open(at: paths.databaseURL)
        let clock = SystemClock()
        blobs = BlobStore(directory: paths.blobsDirectory)
        repository = ItemRepository(database: database, clock: clock)
        kinds = CustomTypeRepository(database: database, clock: clock)
        let services = LocalAIServices.make()
        let database = database
        worker = EnrichmentWorker(
            database: database, blobs: blobs, clock: clock,
            processors: EnrichmentPipeline.processors(services: services)
                + [AutoTagProcessor(database: database, scorer: OpenRouterDecisionScorer(), embedder: services.embedder,
                                    isEnabled: { OpenRouterDecisionScorer.loadKey() != nil })])
        capture = CaptureService(database: database, blobs: blobs, clock: clock, notifier: worker)
        let customTypes = kinds
        search = SmartSearch(database: database, embedder: services.embedder, translator: services.translator,
                             parser: QueryParser(customTypeExists: { customTypes.exists(named: $0) },
                                                 customFieldExists: { customTypes.fieldExists(named: $0) }))
        Task {
            await worker.setOnJobFinished { _, _, _ in Task { @MainActor [weak self] in self?.scheduleReload() } }
            try? await worker.start()
        }
        Task { await reload() }
        listenForShares()
        importShared()
        let worker = worker
        liveSync = LiveSync.app(
            paths: paths, database: database, device: UIDevice.current.name,
            onChange: { [weak self] in
                worker.enrichmentJobsAvailable()
                Task { @MainActor in self?.scheduleReload() }
            },
            onStatus: { [weak self] status in Task { @MainActor in self?.live = status } })
        connect()
        // Simulator testing: SIMCTL_CHILD_MB_SYNC_ON_LAUNCH=1 xcrun simctl launch …
        if ProcessInfo.processInfo.environment["MB_SYNC_ON_LAUNCH"] == "1" { syncNow() }
    }

    // MARK: - Live sync

    /// iOS suspends the app in the background, so it's live only while open
    /// and catches up each time it's opened.
    func connect() { if let liveSync { Task { await liveSync.start() } } }
    func disconnect() { if let liveSync { Task { await liveSync.stop() } } }

    // MARK: - Share extension

    /// Saves what was shared to MiniBrain (Share sheet) since the last import.
    func importShared() {
        guard let inbox = ShareInbox.shared(), !inbox.pending().isEmpty else { return }
        let result = inbox.drain(into: capture)
        if !result.saved.isEmpty { Task { await reload() } }
        if result.failed > 0 { error = "\(result.failed) shared item(s) couldn't be saved." }
    }

    /// The extension posts a Darwin notification after writing to the inbox.
    private func listenForShares() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let model = Unmanaged<AppModel>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in model.importShared() }
            },
            ShareInbox.didShareNotification as CFString, nil, .deliverImmediately)
    }

    func syncNow() {
        guard !isSyncing else { return }
        isSyncing = true
        syncError = nil
        syncStatus = "Starting"
        let paths = paths
        Task {
            do {
                let outcome = try await CloudSync.run(paths: paths) { message in
                    Task { @MainActor in self.syncStatus = message }
                }
                let r = outcome.report
                syncStatus = "Done: \(r.count(.create)) new, \(r.count(.update)) updated, \(r.count(.delete)) deleted here\(outcome.uploaded ? "; bucket updated" : "")."
                Log.shared.info("sync \(syncStatus ?? "")", "sync")
                worker.enrichmentJobsAvailable()
                await liveSync?.localChanged()
                await reload()
            } catch {
                syncStatus = nil
                syncError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                Log.shared.error("sync failed: \(error)", "sync")
            }
            isSyncing = false
        }
    }

    func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    func reload() async {
        do {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                items = try repository.fetchAll().sorted { $0.createdAt > $1.createdAt }
            } else {
                items = try await search.search(text, limit: 200).map(\.item)
            }
            tags = try repository.tags(forItems: items.map(\.id))
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    // MARK: - Capture

    func add(_ payload: CapturePayload) {
        do {
            let item = try capture.capture(payload)
            Log.shared.info("captured item=\(item.id) type=\(item.type.rawValue) title=\(item.title)", "capture")
            Task { await reload() }
        } catch {
            self.error = "Couldn't save: \(error.localizedDescription)"
        }
    }

    func addFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do { add(try FilePayloadReader.payload(forFile: url)) } catch { self.error = "Couldn't read \(url.lastPathComponent)" }
    }

    // MARK: - Items

    func trash(_ item: Item) {
        try? repository.trash(item.id)
        Task { await reload() }
    }

    func kindName(_ item: Item) -> String {
        if let id = item.customTypeID, let type = try? kinds.find(id) { return type.name }
        return item.type.label
    }

    /// Picture for a card: the image itself, else a link/file preview.
    func imageURL(_ item: Item) -> URL? {
        if item.type == .image, let hash = item.blobHash { return blobs.url(for: hash) }
        if let hash = item.meta["preview_blob"]?.stringValue { return blobs.url(for: hash) }
        return nil
    }

    func fileURL(_ item: Item) -> URL? { item.blobHash.flatMap { blobs.url(for: $0) } }
}

extension ItemType {
    var label: String {
        switch self {
        case .text: "Text"
        case .link: "Link"
        case .image: "Image"
        case .pdf: "PDF"
        case .markdown: "Markdown"
        case .file: "File"
        }
    }

    var symbol: String {
        switch self {
        case .text: "doc.text"
        case .link: "link"
        case .image: "photo"
        case .pdf: "doc.richtext"
        case .markdown: "text.document"
        case .file: "doc"
        }
    }
}
