import Foundation
import GRDB
import Testing
@testable import MiniBrainCore

/// In-memory stand-in for the Firebase Realtime Database.
private actor FakeLive: LiveStore {
    private(set) var records: [String: LiveRecord] = [:]
    private(set) var log: [String: LiveLogEntry] = [:]
    private(set) var files: [String: String] = [:]
    private(set) var writes = 0
    private var clock: Int64 = 1_000_000
    private var listeners: [UUID: AsyncThrowingStream<[String: LiveRecord], any Error>.Continuation] = [:]

    nonisolated func changes(since: Int64) -> AsyncThrowingStream<[String: LiveRecord], any Error> {
        AsyncThrowingStream { c in
            let id = UUID()
            c.onTermination = { _ in Task { await self.remove(id) } }
            Task { await self.add(id, c, since) }
        }
    }
    private func add(_ id: UUID, _ c: AsyncThrowingStream<[String: LiveRecord], any Error>.Continuation, _ since: Int64) {
        c.yield(records.filter { ($0.value.at ?? 0) >= since })
        listeners[id] = c
    }
    private func remove(_ id: UUID) { listeners[id] = nil }

    func write(_ write: LiveWrite) {
        writes += 1
        clock += 1000
        var stamped = write.records
        for id in stamped.keys { stamped[id]!.at = clock }
        records.merge(stamped) { _, new in new }
        log.merge(write.log) { _, new in new }
        files.merge(write.files) { _, new in new }
        for listener in listeners.values { listener.yield(stamped) }
    }
    func fileNames() -> [String: String] { files }
    func pruneLog(before ms: Int64) { log = log.filter { $0.value.time >= ms } }
    func drop() { for l in listeners.values { l.finish(throwing: URLError(.networkConnectionLost)) } }
}

/// Counts calls to the bucket.
private actor CountingStore: RemoteStore {
    let inner: FolderRemoteStore
    var uploads = 0, downloads = 0, lists = 0
    var refuse = false
    init(_ inner: FolderRemoteStore) { self.inner = inner }
    func setRefuse(_ value: Bool) { refuse = value }
    private func check() throws { if refuse { throw SyncError.http(403, "denied") } }
    func download(_ name: String, to file: URL) async throws -> Int64? {
        downloads += 1; try check(); return try await inner.download(name, to: file)
    }
    func upload(_ file: URL, as name: String, ifGeneration: Int64) async throws {
        uploads += 1; try check(); try await inner.upload(file, as: name, ifGeneration: ifGeneration)
    }
    func list(prefix: String) async throws -> Set<String> { lists += 1; try check(); return try await inner.list(prefix: prefix) }
}

private struct Device {
    let dir: TempDir
    let paths: AppPaths
    let db: AppDatabase
    let sync: LiveSync
    var repo: ItemRepository { ItemRepository(database: db) }
    var kinds: CustomTypeRepository { CustomTypeRepository(database: db) }
    var blobs: BlobStore { BlobStore(directory: paths.blobsDirectory) }

    init(_ name: String, _ live: FakeLive, _ bucket: CountingStore) throws {
        dir = try TempDir()
        paths = try AppPaths(baseDirectory: dir.url).ensureDirectories()
        db = try AppDatabase.open(at: paths.databaseURL)
        sync = LiveSync(paths: paths, database: db, device: name, debounce: .milliseconds(20)) { (live, bucket) }
    }
    func at(_ date: Date) -> ItemRepository { ItemRepository(database: db, clock: FakeClock(date)) }
    @discardableResult
    func add(_ id: String, _ title: String, blob: String? = nil, kind: String? = nil) throws -> Item {
        try repo.insert(Item(id: id, type: blob == nil ? .text : .image, title: title, blobHash: blob, createdAt: t(0), customTypeID: kind))
    }
    func edit(_ id: String, _ title: String, at date: Date) throws { _ = try at(date).modify(id) { $0.title = title } }
    func ids() throws -> [String] { try repo.fetchAll(includeTrashed: true).map(\.id).sorted() }
}

private let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 86_400).rounded())
private func t(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

@Suite("Live sync")
struct LiveSyncTests {
    private let live = FakeLive()
    private let bucketDir: TempDir
    private let bucket: CountingStore
    private let mac1: Device, mac2: Device, phone: Device
    private var all: [Device] { [mac1, mac2, phone] }

    init() throws {
        bucketDir = try TempDir()
        bucket = CountingStore(FolderRemoteStore(root: bucketDir.url))
        mac1 = try Device("Mac 1", live, bucket)
        mac2 = try Device("Mac 2", live, bucket)
        phone = try Device("iPhone", live, bucket)
    }

    /// Catch-up on every device, twice: enough for any change to travel.
    private func settle() async throws { for _ in 0..<2 { for d in all { try await d.sync.syncOnce() } } }

    // MARK: Same UUID everywhere

    @Test func itemKeepsItsUUIDThroughItsWholeLife() async throws {
        let id = UUID().uuidString
        try mac1.add(id, "Desk")
        try mac1.repo.attachTag("walnut", to: id)
        try await settle()
        for d in all { #expect(try d.ids() == [id]) }
        #expect(try phone.repo.tags(for: id).map(\.name) == ["walnut"])

        try phone.edit(id, "Walnut desk", at: Date().addingTimeInterval(1))
        try await settle()
        for d in all { #expect(try d.repo.fetch(id)?.title == "Walnut desk"); #expect(try d.ids() == [id]) }

        try mac2.at(Date().addingTimeInterval(2)).trash(id)
        try await settle()
        for d in all { #expect(try d.repo.fetch(id)?.trashedAt != nil) }

        try mac1.at(Date().addingTimeInterval(3)).restore(id)
        try await settle()
        for d in all { #expect(try d.repo.fetch(id)?.trashedAt == nil); #expect(try d.ids() == [id]) }
        #expect(await Set(live.records.keys) == [id])
    }

    @Test func recordKeepsDatesExactly() async throws {
        let created = Date(timeIntervalSince1970: 1_766_000_000.123)
        _ = try mac1.repo.insert(Item(id: "a", type: .text, title: "A", createdAt: created))
        try await settle()
        let one = try #require(try mac1.repo.fetch("a")), two = try #require(try mac2.repo.fetch("a"))
        #expect(one == two)
    }

    @Test func sameItemReceivedTwiceStaysOneItem() async throws {
        try mac1.add("a", "A")
        try await mac1.sync.syncOnce()
        let records = await live.records
        _ = try await mac2.sync.receive(records)
        _ = try await mac2.sync.receive(records)
        #expect(try mac2.ids() == ["a"])
    }

    // MARK: Deletes and conflicts

    @Test func permanentDeleteReachesEveryDeviceAndStays() async throws {
        try mac1.add("a", "A")
        try await settle()
        _ = try mac1.repo.deletePermanently(["a"], blobs: nil)
        try await settle()
        for d in all { #expect(try d.ids().isEmpty) }
        #expect(await live.records["a"]?.deleted == true)
    }

    @Test func offlineEditsOfOneItemKeepTheNewestUnderTheSameUUID() async throws {
        try mac1.add("a", "A")
        try await settle()
        try mac1.edit("a", "older", at: t(5))
        try mac2.edit("a", "newest", at: t(9))
        try await mac2.sync.syncOnce()
        try await settle()
        for d in all { #expect(try d.ids() == ["a"]); #expect(try d.repo.fetch("a")?.title == "newest") }
        let lost = await live.log.values.filter { $0.action == .conflictLost }
        #expect(lost.map(\.device) == ["Mac 1"])
        #expect(lost.first?.title == "older")
    }

    @Test func anOlderRecordInFirebaseIsReplacedByTheNewerLocalOne() async throws {
        try mac1.add("a", "A")
        try await settle()
        let old = try #require(await live.records["a"])
        try mac1.edit("a", "new", at: t(5))
        try await mac1.sync.syncOnce()
        await live.write(LiveWrite(records: ["a": old])) // a late writer
        try await settle()
        for d in all { #expect(try d.repo.fetch("a")?.title == "new") }
        #expect(try await live.records["a"]?.version == LiveRecord.ms(t(5)))
    }

    // MARK: Kinds

    @Test func itemArrivesWithItsKind() async throws {
        let kind = try mac1.kinds.create(name: "Products", fields: [FieldDefinition(name: "Price", kind: .text)])
        try mac1.add("a", "Lamp", kind: kind.id)
        try await settle()
        #expect(try phone.kinds.find(kind.id)?.fields == kind.fields)
        #expect(try phone.repo.fetch("a")?.customTypeID == kind.id)
    }

    // MARK: Few calls

    @Test func nothingChangedMeansNoWritesAndNoBucketCalls() async throws {
        try mac1.add("a", "A")
        try await settle()
        let writes = await live.writes, lists = await bucket.lists
        try await settle()
        #expect(await live.writes == writes)
        #expect(await bucket.lists == lists)
        #expect(await bucket.uploads == 0); #expect(await bucket.downloads == 0)
    }

    @Test func aFileCostsOneUploadAndOneDownloadPerDevice() async throws {
        try await settle()
        #expect(await bucket.lists <= 1)
        let hash = try mac1.blobs.store(Data("png".utf8), fileExtension: "png").hash
        try mac1.add("a", "Photo", blob: hash)
        try await settle()
        #expect(try phone.blobs.read(hash) == Data("png".utf8))
        #expect(await bucket.uploads == 1); #expect(await bucket.downloads == 2)

        // Editing the title moves no file.
        try phone.edit("a", "Renamed", at: Date().addingTimeInterval(1))
        try await settle()
        #expect(await bucket.uploads == 1); #expect(await bucket.downloads == 2)
        #expect(await bucket.lists <= 1)
    }

    @Test func filesAlreadyInTheBucketAreNotUploadedAgain() async throws {
        let hash = try mac1.blobs.store(Data("pdf".utf8), fileExtension: "pdf").hash
        try await bucket.inner.upload(try #require(mac1.blobs.url(for: hash)), as: "blobs/\(hash.prefix(2))/\(hash).pdf", ifGeneration: 0)
        try mac1.add("a", "Doc", blob: hash)
        try await settle()
        #expect(await bucket.uploads == 0); #expect(await bucket.lists == 1)
        #expect(try mac2.blobs.exists(hash))
    }

    @Test func manyNewItemsGoInOneWrite() async throws {
        for i in 0..<50 { try mac1.add("i\(i)", "Item \(i)") }
        try await mac1.sync.syncOnce()
        #expect(await live.writes == 1)
    }

    /// The original would be uploaded, then its WebP again.
    @Test func imageWaitsForItsConversionSoOnlyOneFileIsUploaded() async throws {
        let hash = try mac1.blobs.store(Data("png".utf8), fileExtension: "png").hash
        try mac1.add("a", "Photo", blob: hash)
        let now = Date()
        try await mac1.db.writer.write { try EnrichmentQueue.enqueue(itemID: "a", kind: .optimizeImage, now: now, in: $0) }
        try await mac1.sync.syncOnce()
        #expect(await live.records.isEmpty)
        try await mac1.db.writer.write { try $0.execute(sql: "UPDATE enrichment_queue SET status = 'done'") }
        try await mac1.sync.syncOnce()
        #expect(await live.records.count == 1); #expect(await bucket.uploads == 1)
    }

    // MARK: Files unavailable

    @Test func refusedBucketHoldsOnlyItemsWithFiles() async throws {
        await bucket.setRefuse(true)
        let hash = try mac1.blobs.store(Data("png".utf8), fileExtension: "png").hash
        try mac1.add("photo", "Photo", blob: hash)
        try mac1.add("note", "Note")
        try await settle()
        #expect(try phone.ids() == ["note"])
        #expect(await mac1.sync.fileProblem != nil)

        await bucket.setRefuse(false)
        try await settle()
        #expect(try phone.ids() == ["note", "photo"])
        #expect(try phone.blobs.exists(hash))
        #expect(await mac1.sync.fileProblem == nil)
    }

    @Test func fileThatCouldNotBeDownloadedIsFetchedOnTheNextConnect() async throws {
        let hash = try mac1.blobs.store(Data("png".utf8), fileExtension: "png").hash
        try mac1.add("a", "Photo", blob: hash)
        try await mac1.sync.syncOnce()
        await bucket.setRefuse(true)
        try await phone.sync.syncOnce()
        #expect(try phone.ids() == ["a"])
        #expect(try !phone.blobs.exists(hash))
        await bucket.setRefuse(false)
        try await phone.sync.syncOnce()
        #expect(try phone.blobs.exists(hash))
    }

    // MARK: Log

    @Test func everyActionIsLoggedOnceWithoutTheItemText() async throws {
        _ = try mac1.repo.insert(Item(id: "a", type: .text, title: "A", content: "secret body", createdAt: t(0)))
        try await settle()
        try mac2.edit("a", "B", at: t(1)); try await settle()
        try mac2.at(t(2)).trash("a"); try await settle()
        try mac2.at(t(3)).restore("a"); try await settle()
        _ = try phone.repo.deletePermanently(["a"], blobs: nil); try await settle()
        let entries = await live.log.values.sorted { $0.time < $1.time }
        #expect(entries.map(\.action) == [.add, .edit, .trash, .restore, .delete])
        #expect(entries.map(\.device) == ["Mac 1", "Mac 2", "Mac 2", "Mac 2", "iPhone"])
        #expect(entries.allSatisfy { $0.item == "a" })
        let json = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        #expect(!json.contains("secret body"))
    }

    // MARK: State and backup

    @Test func firstRunBacksUpTheLibraryOnce() async throws {
        try mac1.add("a", "A")
        try await settle()
        let backups = try FileManager.default.contentsOfDirectory(atPath: mac1.paths.baseDirectory.appendingPathComponent("backups").path)
        #expect(backups.filter { $0.contains("before-live-sync") && $0.hasSuffix(".db") }.count == 1)
    }

    @Test func laterRunsAskOnlyForRecentChanges() async throws {
        try mac1.add("a", "A")
        try await settle()
        #expect(await mac2.sync.cursor > 1_000_000)
    }

    // MARK: Running

    private func eventually(_ what: Comment, _ body: () async throws -> Bool) async throws {
        for _ in 0..<250 { if try await body() { return }; try await Task.sleep(for: .milliseconds(20)) }
        Issue.record(what)
    }

    @Test func runningDevicesShareChangesByThemselvesAndSurviveADroppedConnection() async throws {
        for d in all { await d.sync.start() }
        try await eventually("all live") { for d in all where await d.sync.status != .live { return false }; return true }
        try mac1.add("a", "A")
        try await eventually("a arrives") { try mac2.ids() == ["a"] && phone.ids() == ["a"] }
        await live.drop()
        try phone.add("b", "B")
        try await eventually("b arrives after reconnect") { try mac1.ids() == ["a", "b"] && mac2.ids() == ["a", "b"] }
        for d in all { await d.sync.stop() }
        #expect(await mac1.sync.status == .off)
    }

    @Test func statusSaysWhenFilesArePaused() async throws {
        await bucket.setRefuse(true)
        await mac1.sync.start()
        try await eventually("files paused") { await mac1.sync.status.problem != nil }
        #expect(await mac1.sync.status.label == "Live, without files")
        await mac1.sync.stop()
    }

    @Test func noKeyMeansOff() async throws {
        let sync = LiveSync(paths: mac1.paths, database: mac1.db, device: "Mac 1") { nil }
        await sync.start()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await sync.status == .off)
    }
}

@Suite("Firebase stream")
struct FirebaseStreamTests {
    private let record = #"{"v":5,"p":"{}","at":77,".priority":77}"#

    @Test func snapshotSingleChangeAndPatch() throws {
        let all = try FirebaseLiveStore.parse(event: "put", data: #"{"path":"/","data":{"a":\#(record)}}"#)
        #expect(all.records["a"] == LiveRecord(version: 5, deleted: false, payload: "{}", at: 77))
        let one = try FirebaseLiveStore.parse(event: "put", data: #"{"path":"/b","data":\#(record)}"#)
        #expect(Array(one.records.keys) == ["b"])
        let patch = try FirebaseLiveStore.parse(event: "patch", data: #"{"path":"/","data":{"c":\#(record),"d":\#(record)}}"#)
        #expect(Set(patch.records.keys) == ["c", "d"])
    }

    @Test func emptyDatabaseIsAnEmptySnapshot() throws {
        let change = try FirebaseLiveStore.parse(event: "put", data: #"{"path":"/","data":null}"#)
        #expect(change.records.isEmpty && change.refetch.isEmpty)
    }

    @Test func partialChangeAsksForTheWholeRecord() throws {
        #expect(try FirebaseLiveStore.parse(event: "put", data: #"{"path":"/a/p","data":"{}"}"#).refetch == ["a"])
        #expect(try FirebaseLiveStore.parse(event: "patch", data: #"{"path":"/a","data":{"v":6}}"#).refetch == ["a"])
    }

    @Test func expiredTokenEndsTheStream() {
        #expect(throws: SyncError.self) { try FirebaseLiveStore.parse(event: "auth_revoked", data: #""credential is no longer valid""#) }
        #expect(throws: SyncError.self) { try FirebaseLiveStore.parse(event: "cancel", data: "null") }
    }
}
