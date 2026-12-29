import Foundation
import GRDB

/// Keeps this library and the live database the same while the app runs.
/// Received records go through `LibraryMerger`, so the rules are those of
/// `mbtool sync`: same UUID = same item, the newest edit wins.
///
/// Few calls by design: one open stream in, one write per burst of edits
/// out, and the bucket is only touched for a file nobody has uploaded yet
/// (one upload) or this device lacks (one download).
public actor LiveSync {
    public enum Status: Sendable, Equatable {
        case off, connecting, live
        /// Text syncs, images and PDFs don't.
        case filesPaused(String)
        case offline(String)

        public var label: String {
            switch self {
            case .off: "Off"
            case .connecting: "Connecting…"
            case .live: "Live"
            case .filesPaused: "Live, without files"
            case .offline: "Offline"
            }
        }
        public var problem: String? {
            switch self {
            case .filesPaused(let why), .offline(let why): why
            default: nil
            }
        }
    }
    public typealias Connect = @Sendable () throws -> (live: any LiveStore, bucket: any RemoteStore)?

    /// `<library>/sync/live.json`. Losing it only means a full catch-up.
    private struct State: Codable {
        /// Latest server time seen.
        var cursor: Int64 = 0
        /// The version of each record Firebase and this device agree on.
        var synced: [String: LiveStamp] = [:]
        /// Files known to be in the bucket: hash → name.
        var files: [String: String] = [:]
        var filesKnown = false
        var lastPrune: Int64 = 0
    }

    static let batchSize = 100
    static let logRetention: Int64 = 90 * 86_400_000
    /// How long an image may wait for its WebP before the original is sent.
    static let conversionWait: TimeInterval = 60

    private let paths: AppPaths
    private let database: AppDatabase
    private let blobs: BlobStore
    private let device: String
    private let debounce: Duration
    private let connect: Connect
    private let onChange: @Sendable () -> Void
    private let onStatus: @Sendable (Status) -> Void

    private var state = State()
    private var loaded = false
    private var task: Task<Void, Never>?
    private var observer: AnyDatabaseCancellable?
    private var poke: AsyncStream<Void>.Continuation?
    public private(set) var status = Status.off
    /// Why files can't be moved right now (text keeps syncing).
    public private(set) var fileProblem: String?
    var cursor: Int64 { state.cursor }

    /// `connect` returns nil when there is no key yet.
    public init(paths: AppPaths, database: AppDatabase, device: String, debounce: Duration = .seconds(1),
                onChange: @escaping @Sendable () -> Void = {}, onStatus: @escaping @Sendable (Status) -> Void = { _ in },
                connect: @escaping Connect) {
        self.paths = paths
        self.database = database
        self.device = device
        self.debounce = debounce
        self.onChange = onChange
        self.onStatus = onStatus
        self.connect = connect
        blobs = BlobStore(directory: paths.blobsDirectory)
    }

    // MARK: - Running

    /// (Re)connects now: at launch, after wake, when the key changes.
    public func start() {
        task?.cancel()
        if observer == nil {
            observer = DatabaseRegionObservation(tracking: [Table("items"), Table("custom_types"), Table("deleted_items")])
                .start(in: database.writer, onError: { _ in }, onChange: { [weak self] _ in Task { await self?.localChanged() } })
        }
        task = Task { await run() }
    }

    public func stop() {
        task?.cancel()
        task = nil
        observer = nil
        set(.off)
    }

    /// Something was saved, edited or deleted here.
    public func localChanged() { poke?.yield() }

    private func set(_ new: Status) {
        guard new != status else { return }
        status = new
        if case .offline = new {} else { Log.shared.info("live sync: \(new.label)", "sync") }
        onStatus(new)
    }

    /// From a connection's own task: silent once it was stopped or replaced.
    private func report(_ new: Status) {
        if !Task.isCancelled { set(new) }
    }

    private func showLive() { report(fileProblem.map(Status.filesPaused) ?? .live) }

    private func run() async {
        var delay = 1.0
        while !Task.isCancelled {
            do {
                guard let stores = try connect() else { return report(.off) }
                report(.connecting)
                try await stay(stores) { delay = 1 }
            } catch {
                if Task.isCancelled { return }
                if case SyncError.live(401, _) = error { delay = 60 }
                if case SyncError.live(403, _) = error { delay = 60 }
                Log.shared.warning("live sync offline, retry in \(Int(delay)) s: \(error)", "sync")
                report(.offline((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 60)
        }
    }

    /// One connection: catch up, send ours, then follow both sides.
    private func stay(_ stores: (live: any LiveStore, bucket: any RemoteStore), connected: () -> Void) async throws {
        let (pokes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        poke = continuation
        defer { continuation.finish() }
        var changes = try await catchUp(stores).makeAsyncIterator()
        connected()
        showLive()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                for await _ in pokes {
                    try await Task.sleep(for: debounce)
                    if try await push(stores) { await pushAgainSoon() }
                    await showLive()
                }
            }
            defer { group.cancelAll() }
            while let records = try await changes.next(isolation: self) { try await receive(records, bucket: stores.bucket) }
            try Task.checkCancellation()
            throw URLError(.networkConnectionLost)
        }
    }

    /// For an image whose conversion wasn't finished.
    private func pushAgainSoon() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.localChanged()
        }
    }

    /// One catch-up without staying connected.
    public func syncOnce() async throws {
        guard let stores = try connect() else { return }
        _ = try await catchUp(stores)
    }

    /// Theirs first, then ours: an old offline edit never replaces a newer one.
    private func catchUp(_ stores: (live: any LiveStore, bucket: any RemoteStore)) async throws -> AsyncThrowingStream<[String: LiveRecord], any Error> {
        try load()
        fileProblem = nil
        // Overlaps a little: writes made together can become visible out of order.
        let stream = stores.live.changes(since: max(0, state.cursor - 10_000))
        for try await first in stream {
            try await receive(first, bucket: stores.bucket)
            break
        }
        try await learnFiles(stores)
        try await fetchMissingFiles(stores.bucket)
        if try await push(stores) { pushAgainSoon() }
        let now = LiveRecord.ms(Date())
        if now - state.lastPrune > 7 * 86_400_000 {
            try await stores.live.pruneLog(before: now - Self.logRetention)
            state.lastPrune = now
            try save()
        }
        return stream
    }

    // MARK: - Receiving

    /// Applies records; already known ones cost nothing.
    @discardableResult
    func receive(_ records: [String: LiveRecord], bucket: (any RemoteStore)? = nil) async throws -> Int {
        try load()
        var news: [String: (record: LiveRecord, payload: LivePayload)] = [:]
        for (id, record) in records {
            if let known = state.synced[id], record.stamp <= known {
                // Older than what we agreed on: a late writer. Ours goes out again.
                if record.stamp < known { state.synced[id] = record.stamp }
                continue
            }
            let payload = try LivePayload(json: record.payload)
            for name in payload.files { state.files[Self.hash(ofFile: name)] = name }
            news[id] = (record, payload)
        }
        if let bucket {
            let local = try stamps()
            for (id, new) in news where new.payload.item != nil && local[id].map({ $0 < new.record.stamp }) ?? true {
                for name in new.payload.files { try await download(Self.hash(ofFile: name), from: bucket) }
            }
        }
        var changed = false
        for batch in Self.batches(news.mapValues(\.payload)) {
            let report = try merge(batch)
            changed = changed || report.localChanged
        }
        for (id, new) in news {
            state.synced[id] = LiveStamp(version: new.record.version, deleted: new.record.deleted, trashed: new.payload.item?.trashedAt != nil)
        }
        state.cursor = max(state.cursor, records.values.compactMap(\.at).max() ?? 0)
        try save()
        if changed { onChange() }
        // A late writer or a lost conflict leaves something to send.
        if !records.isEmpty { localChanged() }
        return news.count
    }

    /// Go out with the next push.
    private var lostEdits: [String: LiveLogEntry] = [:]
    private var newFiles: [String: String] = [:]

    private func merge(_ payloads: [LivePayload]) throws -> MergeReport {
        let theirs = try AppDatabase.inMemory()
        try theirs.writer.write { db in try Self.fill(db, with: payloads) }
        let logURL = paths.baseDirectory.appendingPathComponent("sync/log.jsonl")
        let report = try theirs.writer.read { remote in
            try database.writer.write { db in
                let report = try LibraryMerger.merge(remote: remote, into: db, combineTags: false, now: Date())
                try LibrarySync.append(report.entries, to: logURL)
                return report
            }
        }
        var released = report.releasedFiles
        for entry in report.entries {
            guard let old = entry.old, entry.action == .update || entry.action == .delete else { continue }
            released.formUnion(LibraryMerger.files(of: old))
            // Edited here since the last sync, and beaten by a newer edit.
            let time = LiveRecord.ms(LibraryMerger.time(old))
            if let known = state.synced[old.id], time > known.version {
                let lost = LiveLogEntry(action: .conflictLost, item: old.id, title: old.title, device: device, time: time)
                lostEdits[lost.key] = lost
            }
        }
        for hash in released { _ = try? blobs.deleteIfUnreferenced(hash, database: database) }
        return report
    }

    /// A small library holding just these records.
    private static func fill(_ db: Database, with payloads: [LivePayload]) throws {
        for payload in payloads {
            guard let kind = payload.kind else { continue }
            let date = payload.kindUpdatedAt ?? kind.createdAt
            if let known = try Date.fetchOne(db, sql: "SELECT updated_at FROM custom_types WHERE id = ?", arguments: [kind.id]), known >= date { continue }
            try kind.save(db)
            try db.execute(sql: "UPDATE custom_types SET updated_at = ? WHERE id = ?", arguments: [date, kind.id])
        }
        for payload in payloads {
            if let item = payload.item {
                try item.insert(db)
                for tag in payload.tags { try ItemRepository.attachTag(tag.name, to: item.id, source: tag.source, in: db) }
                for var job in payload.jobs {
                    job.id = nil
                    try job.insert(db)
                }
            }
        }
        for payload in payloads {
            guard let id = payload.deletedID, let date = payload.deletedAt else { continue }
            try db.execute(sql: "INSERT OR REPLACE INTO deleted_items(id, entity, deleted_at) VALUES (?, ?, ?)",
                           arguments: [id, payload.deletedEntity ?? "item", date])
        }
    }

    /// Usually one batch. Two kinds with one name can't share a library, so
    /// the second goes in a batch of its own and is combined by the merger.
    private static func batches(_ payloads: [String: LivePayload]) -> [[LivePayload]] {
        var batches: [(names: [String: String], payloads: [LivePayload])] = []
        for (id, payload) in payloads.sorted(by: { $0.key < $1.key }) {
            var payload = payload
            if payload.deletedAt != nil { payload.deletedID = id }
            let name = payload.kind?.name.lowercased()
            let index = batches.firstIndex { batch in name.map { batch.names[$0] ?? payload.kind!.id == payload.kind!.id } ?? true }
            if index == nil { batches.append(([:], [])) }
            let i = index ?? batches.count - 1
            if let name { batches[i].names[name] = payload.kind!.id }
            batches[i].payloads.append(payload)
        }
        return batches.map(\.payloads)
    }

    // MARK: - Sending

    /// Sends what changed here since the last agreement. True when an image
    /// was left for later because its conversion isn't finished.
    @discardableResult
    private func push(_ stores: (live: any LiveStore, bucket: any RemoteStore)) async throws -> Bool {
        let changed = try stamps().filter { id, stamp in state.synced[id].map { $0 < stamp } ?? true }
        let waiting = changed.isEmpty ? [] : try converting()
        let ready = changed.keys.filter { !waiting.contains($0) }.sorted()
        for start in stride(from: 0, to: max(ready.count, lostEdits.isEmpty && newFiles.isEmpty ? 0 : 1), by: Self.batchSize) {
            var write = LiveWrite()
            var sent: [String: LiveStamp] = [:]
            for (id, entry) in try records(ready[min(start, ready.count)..<min(start + Self.batchSize, ready.count)]) {
                var payload = entry.payload
                if let item = payload.item {
                    guard let names = try await upload(LibraryMerger.files(of: item), to: stores.bucket) else { continue }
                    payload.files = names
                }
                write.records[id] = LiveRecord(version: entry.stamp.version, deleted: entry.stamp.deleted, payload: try payload.json())
                sent[id] = entry.stamp
                if payload.item != nil || payload.deletedEntity == "item" {
                    let log = LiveLogEntry(action: action(entry.stamp, before: state.synced[id]), item: id,
                                           title: payload.item?.title ?? "", device: device, time: entry.stamp.version)
                    write.log[log.key] = log
                }
            }
            let lost = lostEdits
            write.log.merge(lost) { new, _ in new }
            write.files = newFiles
            guard !write.records.isEmpty || !write.log.isEmpty || !write.files.isEmpty else { continue }
            try await stores.live.write(write)
            for key in lost.keys { lostEdits[key] = nil }
            for hash in write.files.keys { newFiles[hash] = nil }
            state.synced.merge(sent) { _, new in new }
            try save()
        }
        return !waiting.isDisjoint(with: changed.keys)
    }

    private func action(_ new: LiveStamp, before old: LiveStamp?) -> LiveLogEntry.Action {
        if new.deleted { return .delete }
        guard let old, !old.deleted else { return new.trashed ? .trash : .add }
        if new.trashed != old.trashed { return new.trashed ? .trash : .restore }
        return .edit
    }

    /// The state of everything in this library.
    private func stamps() throws -> [String: LiveStamp] {
        try database.writer.read { db in
            var out: [String: LiveStamp] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, updated_at, trashed_at FROM items") {
                let trashed: Date? = row["trashed_at"]
                out[row["id"]] = LiveStamp(version: LiveRecord.ms(max(row["updated_at"], trashed ?? .distantPast)), trashed: trashed != nil)
            }
            for row in try Row.fetchAll(db, sql: "SELECT id, coalesce(updated_at, created_at) AS time FROM custom_types") {
                out[row["id"]] = LiveStamp(version: LiveRecord.ms(row["time"]))
            }
            for row in try Row.fetchAll(db, sql: "SELECT id, deleted_at FROM deleted_items") {
                out[row["id"]] = LiveStamp(version: LiveRecord.ms(row["deleted_at"]), deleted: true)
            }
            return out
        }
    }

    /// Images just saved, whose WebP replaces the original in a moment.
    private func converting() throws -> Set<String> {
        try database.writer.read { db in
            try String.fetchSet(db, sql: """
                SELECT item_id FROM enrichment_queue
                 WHERE kind = 'optimize_image' AND status IN ('pending', 'running') AND attempts = 0 AND created_at > ?
                """, arguments: [Date().addingTimeInterval(-Self.conversionWait)])
        }
    }

    private func records(_ ids: ArraySlice<String>) throws -> [(String, (stamp: LiveStamp, payload: LivePayload))] {
        try database.writer.read { db in
            func kindDate(_ kind: CustomType) throws -> Date? {
                try Date.fetchOne(db, sql: "SELECT updated_at FROM custom_types WHERE id = ?", arguments: [kind.id])
            }
            return try ids.compactMap { id in
                var payload = LivePayload()
                if let item = try Item.fetchOne(db, key: id) {
                    payload.item = item
                    payload.tags = try ItemRepository.tags(for: id, in: db)
                    payload.jobs = try EnrichmentQueue.jobs(for: id, in: db)
                    if let kindID = item.customTypeID, let kind = try CustomType.fetchOne(db, key: kindID) {
                        payload.kind = kind
                        payload.kindUpdatedAt = try kindDate(kind)
                    }
                    return (id, (LiveStamp(version: LiveRecord.ms(LibraryMerger.time(item)), trashed: item.trashedAt != nil), payload))
                }
                if let kind = try CustomType.fetchOne(db, key: id) {
                    payload.kind = kind
                    payload.kindUpdatedAt = try kindDate(kind)
                    return (id, (LiveStamp(version: LiveRecord.ms(payload.kindUpdatedAt ?? kind.createdAt)), payload))
                }
                guard let row = try Row.fetchOne(db, sql: "SELECT entity, deleted_at FROM deleted_items WHERE id = ?", arguments: [id]) else { return nil }
                let date: Date = row["deleted_at"]
                payload.deletedEntity = row["entity"]
                payload.deletedAt = date
                return (id, (LiveStamp(version: LiveRecord.ms(date), deleted: true), payload))
            }
        }
    }

    // MARK: - Files

    private static func hash(ofFile name: String) -> String { String(name.prefix(64)) }
    private static func object(_ name: String) -> String { "blobs/\(name.prefix(2))/\(name)" }

    /// Which files the bucket has. Asked once per device, from the live
    /// database; the bucket itself is listed once ever, by the first device.
    private func learnFiles(_ stores: (live: any LiveStore, bucket: any RemoteStore)) async throws {
        guard !state.filesKnown else { return }
        var names = try await stores.live.fileNames()
        if names.isEmpty {
            do {
                for object in try await stores.bucket.list(prefix: "blobs/") {
                    let name = (object as NSString).lastPathComponent
                    names[Self.hash(ofFile: name)] = name
                }
            } catch { return try fileFailed(error) }
            names["listed"] = "yes" // even when empty: the next device needn't look
            newFiles = names // goes out with the next push
        }
        state.files.merge(names) { _, new in new }
        state.filesKnown = true
        try save()
    }

    /// Names of the item's files in the bucket, uploading new ones; nil when
    /// that isn't possible now, so the item waits (it never arrives without them).
    private func upload(_ hashes: [String], to bucket: any RemoteStore) async throws -> [String]? {
        var names: [String] = []
        for hash in hashes {
            if let name = state.files[hash] { names.append(name); continue }
            guard let url = blobs.url(for: hash) else { continue } // lost here: nothing to send
            guard fileProblem == nil else { return nil }
            let name = url.lastPathComponent
            do { try await bucket.upload(url, as: Self.object(name), ifGeneration: 0) }
            catch SyncError.remoteChanged {} // already there: same name, same bytes
            catch { try fileFailed(error); return nil }
            state.files[hash] = name
            newFiles[hash] = name
            names.append(name)
        }
        return names
    }

    private func download(_ hash: String, from bucket: any RemoteStore) async throws {
        guard fileProblem == nil, !blobs.exists(hash), let name = state.files[hash] else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("minibrain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            guard try await bucket.download(Self.object(name), to: temp) != nil else { return }
            let data = try Data(contentsOf: temp)
            guard BlobStore.hash(of: data) == hash else { throw SyncError.corruptDownload(name) }
            try blobs.store(data, fileExtension: (name as NSString).pathExtension)
        } catch { try fileFailed(error) }
    }

    /// Files that couldn't be downloaded when their item arrived.
    private func fetchMissingFiles(_ bucket: any RemoteStore) async throws {
        let items = try await database.writer.read { try Item.fetchAll($0) }
        var fetched = false
        for hash in Set(items.flatMap(LibraryMerger.files(of:))) where !blobs.exists(hash) {
            try await download(hash, from: bucket)
            fetched = fetched || blobs.exists(hash)
        }
        if fetched { onChange() }
    }

    /// Network trouble ends the connection (and is retried); a refusal only
    /// pauses files until the next connection.
    private func fileFailed(_ error: any Error) throws {
        if error is URLError || error is CancellationError { throw error }
        fileProblem = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        Log.shared.warning("live sync: files paused: \(error)", "sync")
    }

    // MARK: - State

    private var stateURL: URL { paths.baseDirectory.appendingPathComponent("sync/live.json") }

    private func load() throws {
        guard !loaded else { return }
        if let data = try? Data(contentsOf: stateURL), let saved = try? JSONDecoder().decode(State.self, from: data) {
            state = saved
        } else if !FileManager.default.fileExists(atPath: stateURL.path) {
            try database.backup(toDirectory: paths.baseDirectory.appendingPathComponent("backups"), label: "before-live-sync")
        }
        loaded = true
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }
}

extension LiveSync {
    /// The app's live sync: Firebase for items (its own key), the Sync
    /// button's bucket and key for files. `isAllowed`: false keeps a
    /// development library out of it.
    public static func app(paths: AppPaths, database: AppDatabase, device: String, isAllowed: Bool = true,
                           onChange: @escaping @Sendable () -> Void, onStatus: @escaping @Sendable (Status) -> Void) -> LiveSync {
        LiveSync(paths: paths, database: database, device: device, onChange: onChange, onStatus: onStatus) {
            guard isAllowed else { Log.shared.info("live sync off: development library", "sync"); return nil }
            guard let key = CloudSync.keyData(paths, for: .firebase) else { Log.shared.info("live sync off: no Firebase key", "sync"); return nil }
            let bucket: any RemoteStore = if let key = CloudSync.keyData(paths, for: .bucket) {
                try GCSRemoteStore(bucket: CloudSync.bucket, keyData: key)
            } else { NoBucket() }
            return (try FirebaseLiveStore(keyData: key), bucket)
        }
    }

    /// No bucket key: text syncs, files wait.
    private struct NoBucket: RemoteStore {
        private var error: SyncError { .badKey("none for the bucket. Import it in Settings to sync images and PDFs.") }
        func download(_ name: String, to file: URL) async throws -> Int64? { throw error }
        func upload(_ file: URL, as name: String, ifGeneration: Int64) async throws { throw error }
        func list(prefix: String) async throws -> Set<String> { throw error }
    }
}
