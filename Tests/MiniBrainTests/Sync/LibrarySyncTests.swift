import Foundation
import GRDB
import Testing
@testable import MiniBrainCore

/// One simulated Mac: an on-disk library, opened only while it's used.
private struct Mac {
    let dir: TempDir
    let paths: AppPaths
    let sync: LibrarySync
    var blobs: BlobStore { BlobStore(directory: paths.blobsDirectory) }

    init(_ remote: any RemoteStore) throws {
        dir = try TempDir()
        paths = try AppPaths(baseDirectory: dir.url).ensureDirectories()
        sync = LibrarySync(paths: paths, remote: remote)
        try open { _ in }
    }

    @discardableResult
    func open<T>(_ body: (AppDatabase) throws -> T) throws -> T {
        let db = try AppDatabase.open(at: paths.databaseURL)
        defer { try? db.writer.close() }
        return try body(db)
    }

    func repo<T>(at date: Date = Date(), _ body: (ItemRepository) throws -> T) throws -> T {
        try open { try body(ItemRepository(database: $0, clock: FakeClock(date))) }
    }
    func kinds<T>(_ body: (CustomTypeRepository) throws -> T) throws -> T { try open { try body(CustomTypeRepository(database: $0)) } }

    func add(_ id: String, _ title: String, at date: Date = t(0), blob: String? = nil, kind: String? = nil) throws {
        _ = try repo { try $0.insert(Item(id: id, type: .text, title: title, blobHash: blob, createdAt: date, customTypeID: kind)) }
    }
    func edit(_ id: String, _ title: String, at date: Date) throws { _ = try repo(at: date) { try $0.modify(id) { $0.title = title } } }
    func item(_ id: String) throws -> Item? { try repo { try $0.fetch(id) } }
    func titles() throws -> Set<String> { Set(try repo { try $0.fetchAll(includeTrashed: true) }.map(\.title)) }
    func tags(_ id: String) throws -> [String] { try repo { try $0.tags(for: id) }.map(\.name) }
    func setDeleted(_ id: String, at date: Date) throws {
        try open { try $0.writer.write { try $0.execute(sql: "UPDATE deleted_items SET deleted_at = ? WHERE id = ?", arguments: [date, id]) } }
    }
    func deletedAt(_ id: String) throws -> Date? {
        try open { try $0.writer.read { try Date.fetchOne($0, sql: "SELECT deleted_at FROM deleted_items WHERE id = ?", arguments: [id]) } }
    }
    func log() throws -> [SyncLogEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard FileManager.default.fileExists(atPath: sync.logURL.path) else { return [] }
        return try String(contentsOf: sync.logURL, encoding: .utf8).split(separator: "\n").map { try decoder.decode(SyncLogEntry.self, from: Data($0.utf8)) }
    }
}

/// Minutes from a fixed point one day ago.
private let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 86_400).rounded())
private func t(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

/// Lets a test act between the download and the upload.
private actor InterferingStore: RemoteStore {
    let inner: FolderRemoteStore
    var before: (@Sendable () async throws -> Void)?
    init(_ inner: FolderRemoteStore) { self.inner = inner }
    func arm(_ body: @escaping @Sendable () async throws -> Void) { before = body }
    func download(_ name: String, to file: URL) async throws -> Int64? { try await inner.download(name, to: file) }
    func list(prefix: String) async throws -> Set<String> { try await inner.list(prefix: prefix) }
    func upload(_ file: URL, as name: String, ifGeneration: Int64) async throws {
        if name == LibrarySync.databaseName, let body = before { before = nil; try await body() }
        try await inner.upload(file, as: name, ifGeneration: ifGeneration)
    }
}

@Suite struct LibrarySyncTests {
    private let bucket: TempDir
    private let store: FolderRemoteStore
    private let mac1: Mac, mac2: Mac

    init() throws {
        bucket = try TempDir()
        store = FolderRemoteStore(root: bucket.url)
        mac1 = try Mac(store)
        mac2 = try Mac(store)
    }

    /// Both Macs hold "shared"; the bucket has MAC1's library.
    private func start() async throws {
        try mac1.add("shared", "Shared")
        try mac2.add("shared", "Shared")
        _ = try await mac1.sync.initialize()
    }

    @Test func createsMissingItemsBothWays() async throws {
        try await start()
        try mac1.add("a", "Only 1"); try mac2.add("b", "Only 2")
        _ = try await mac1.sync.sync(combineTags: true)
        let second = try await mac2.sync.sync(combineTags: true)
        #expect(second.report.count(.create) == 1 && second.report.unchanged == 1 && second.uploaded)
        _ = try await mac1.sync.sync(combineTags: false)
        #expect(try mac1.titles() == ["Shared", "Only 1", "Only 2"])
        #expect(try mac2.titles() == ["Shared", "Only 1", "Only 2"])
        // Nothing left to do on either side.
        for mac in [mac1, mac2] {
            let again = try await mac.sync.sync(combineTags: false)
            #expect(!again.report.localChanged && !again.uploaded && again.backup == nil && again.report.unchanged == 3)
        }
    }

    @Test func latestEditWinsAndTheLoserIsLogged() async throws {
        try mac1.add("x", "old"); try mac2.add("x", "old")
        try mac1.add("y", "old"); try mac2.add("y", "old")
        try mac1.edit("x", "x from 1", at: t(10)); try mac2.edit("x", "x from 2", at: t(5))
        try mac1.edit("y", "y from 1", at: t(5)); try mac2.edit("y", "y from 2", at: t(10))
        _ = try await mac1.sync.initialize()
        let out = try await mac2.sync.sync(combineTags: false)
        #expect(out.uploaded)
        #expect(try mac2.titles() == ["x from 1", "y from 2"])
        let log = try mac2.log()
        #expect(log.first { $0.id == "x" }?.action == .update)
        #expect(log.first { $0.id == "x" }?.old?.title == "x from 2")
        #expect(log.first { $0.id == "y" }?.action == .keepLocal)
        #expect(log.first { $0.id == "y" }?.old?.title == "y from 1")
        _ = try await mac1.sync.sync(combineTags: false)
        #expect(try mac1.titles() == ["x from 1", "y from 2"])
        let mode = try FileManager.default.attributesOfItem(atPath: mac2.sync.logURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func deleteReachesTheOtherMacAndStaysDeleted() async throws {
        try await start()
        try mac1.repo { try $0.delete("shared") }
        let when = try #require(try mac1.deletedAt("shared"))
        #expect(try await mac1.sync.sync(combineTags: false).uploaded)
        #expect(try mac1.item("shared") == nil)
        let out = try await mac2.sync.sync(combineTags: false)
        #expect(out.report.count(.delete) == 1)
        #expect(try mac2.item("shared") == nil)
        #expect(try mac2.deletedAt("shared") == when) // original date, not "now"
        #expect(try mac2.log().last?.old?.title == "Shared")
        #expect(try await mac1.sync.sync(combineTags: false).report.localChanged == false)
        #expect(try mac1.item("shared") == nil)
    }

    @Test func editAfterDeleteBringsTheItemBack() async throws {
        try await start()
        try mac1.repo { try $0.delete("shared") }
        try mac1.setDeleted("shared", at: t(5))
        _ = try await mac1.sync.sync(combineTags: false)
        try mac2.edit("shared", "Edited later", at: t(10))
        #expect(try await mac2.sync.sync(combineTags: false).report.count(.delete) == 0)
        _ = try await mac1.sync.sync(combineTags: false)
        #expect(try mac1.titles() == ["Edited later"] && mac2.titles() == ["Edited later"])
        #expect(try mac1.deletedAt("shared") == nil && mac2.deletedAt("shared") == nil)
    }

    @Test func deleteKnownOnlyHereIsNotUndoneByTheBucket() async throws {
        try await start()
        try mac2.repo { try $0.delete("shared") }
        let out = try await mac2.sync.sync(combineTags: true)
        #expect(out.report.count(.create) == 0 && out.uploaded)
        _ = try await mac1.sync.sync(combineTags: true)
        #expect(try mac1.item("shared") == nil && mac2.item("shared") == nil)
    }

    @Test func trashRestoreAndTagsTravel() async throws {
        try await start()
        try mac1.repo(at: t(5)) { try $0.trash("shared"); try $0.userAddTag("work", to: "shared") }
        _ = try await mac1.sync.sync(combineTags: false)
        _ = try await mac2.sync.sync(combineTags: false)
        #expect(try mac2.item("shared")?.isTrashed == true)
        #expect(try mac2.tags("shared") == ["work"])
        try mac2.repo(at: t(9)) { try $0.restore("shared"); try $0.userRemoveTag("work", from: "shared") }
        _ = try await mac2.sync.sync(combineTags: false)
        _ = try await mac1.sync.sync(combineTags: false)
        #expect(try mac1.item("shared")?.isTrashed == false)
        #expect(try mac1.tags("shared").isEmpty)
    }

    @Test func firstSyncCombinesUndatedTags() async throws {
        try mac1.add("shared", "Shared"); try mac2.add("shared", "Shared")
        for (mac, tag) in [(mac1, "one"), (mac2, "two")] {
            try mac.open { try $0.writer.write { try ItemRepository.attachTag(tag, to: "shared", source: .user, in: $0) } }
        }
        _ = try await mac1.sync.initialize()
        _ = try await mac2.sync.sync(combineTags: true)
        _ = try await mac1.sync.sync(combineTags: true)
        #expect(try mac1.tags("shared") == ["one", "two"] && mac2.tags("shared") == ["one", "two"])
    }

    @Test func filesArriveWithTheirItemsAndLeaveWithThem() async throws {
        let data = Data("file bytes".utf8)
        let hash = try mac1.blobs.store(data, fileExtension: "bin").hash
        try mac1.add("f", "File", blob: hash)
        _ = try await mac1.sync.initialize()
        #expect(try await mac2.sync.sync(combineTags: true).missingFiles.isEmpty)
        #expect(try mac2.blobs.read(hash) == data)
        try mac1.repo { _ = try $0.deletePermanently(["f"], blobs: mac1.blobs) }
        _ = try await mac1.sync.sync(combineTags: false)
        _ = try await mac2.sync.sync(combineTags: false)
        #expect(!mac2.blobs.exists(hash))
    }

    @Test func damagedDownloadChangesNothing() async throws {
        let hash = try mac1.blobs.store(Data("good".utf8), fileExtension: "bin").hash
        try mac1.add("f", "File", blob: hash)
        _ = try await mac1.sync.initialize()
        try Data("bad".utf8).write(to: bucket.url.appendingPathComponent("blobs/\(hash.prefix(2))/\(hash).bin"))
        await #expect(throws: SyncError.self) { try await mac2.sync.sync(combineTags: true) }
        #expect(try mac2.titles().isEmpty && mac2.log().isEmpty)
    }

    @Test func dryRunChangesNothing() async throws {
        try await start()
        try mac2.add("b", "Only 2"); try mac1.add("a", "Only 1")
        _ = try await mac1.sync.sync(combineTags: false)
        let before = try Data(contentsOf: bucket.url.appendingPathComponent("brain.db"))
        let out = try await mac2.sync.sync(combineTags: true, dryRun: true)
        #expect(out.report.count(.create) == 1 && out.report.localOnly == 1 && !out.uploaded)
        #expect(try mac2.titles() == ["Shared", "Only 2"] && mac2.log().isEmpty)
        #expect(try Data(contentsOf: bucket.url.appendingPathComponent("brain.db")) == before)
    }

    @Test func initNeverReplacesTheBucketAndSyncNeedsInit() async throws {
        await #expect(throws: SyncError.notInitialized) { try await mac2.sync.sync(combineTags: true) }
        try await start()
        await #expect(throws: SyncError.alreadyInitialized) { try await mac2.sync.initialize() }
    }

    @Test func uploadsAtTheSameTimeLoseNothing() async throws {
        try await start()
        let racing = InterferingStore(store)
        let mac3 = try Mac(racing)
        try mac3.add("c", "Only 3"); try mac2.add("b", "Only 2")
        await racing.arm { [mac2] in _ = try await mac2.sync.sync(combineTags: true) }
        _ = try await mac3.sync.sync(combineTags: true)
        #expect(try mac3.titles() == ["Shared", "Only 2", "Only 3"])
        _ = try await mac1.sync.sync(combineTags: true)
        #expect(try mac1.titles() == ["Shared", "Only 2", "Only 3"])
    }

    @Test func backupHoldsTheLibraryFromBefore() async throws {
        try await start()
        try mac1.edit("shared", "New", at: t(5))
        _ = try await mac1.sync.sync(combineTags: false)
        let backup = try #require(try await mac2.sync.sync(combineTags: false).backup)
        let title = try await DatabaseQueue(path: backup.path).read { try String.fetchOne($0, sql: "SELECT title FROM items") }
        #expect(title == "Shared")
    }

    @Test func sameKindMadeOnBothMacsBecomesOne() async throws {
        let k1 = try mac1.kinds { try $0.create(name: "Products", fields: [.init(name: "Price", kind: .text)]) }
        let k2 = try mac2.kinds { try $0.create(name: "products", fields: [.init(name: "price", kind: .text), .init(name: "Size", kind: .text)]) }
        try mac1.add("p1", "P1", kind: k1.id); try mac2.add("p2", "P2", kind: k2.id)
        _ = try mac1.kinds { try $0.setFieldValues([k1.fields[0].id: "10"], for: "p1") }
        _ = try mac2.kinds { try $0.setFieldValues([k2.fields[0].id: "20", k2.fields[1].id: "L"], for: "p2") }
        _ = try await mac1.sync.initialize()
        _ = try await mac2.sync.sync(combineTags: true)
        _ = try await mac1.sync.sync(combineTags: true)
        for mac in [mac1, mac2] {
            let kinds = try mac.kinds { try $0.all() }
            #expect(kinds.map(\.id) == [k1.id])
            #expect(kinds.first?.fields.map(\.name) == ["Price", "Size"])
            #expect(try mac.item("p2")?.customTypeID == k1.id)
            #expect(try mac.item("p2")?.fieldValues == [k1.fields[0].id: "20", k2.fields[1].id: "L"])
            #expect(try mac.item("p1")?.fieldValues == [k1.fields[0].id: "10"])
        }
        #expect(try await mac2.sync.sync(combineTags: false).uploaded == false)
    }

    @Test func kindEditAndDeleteTravel() async throws {
        var kind = try mac1.kinds { try $0.create(name: "Books") }
        try mac1.add("b", "Book", kind: kind.id)
        _ = try await mac1.sync.initialize()
        _ = try await mac2.sync.sync(combineTags: true)
        kind.name = "Novels"
        _ = try mac1.kinds { try $0.update(kind) }
        _ = try await mac1.sync.sync(combineTags: false)
        _ = try await mac2.sync.sync(combineTags: false)
        #expect(try mac2.kinds { try $0.all() }.map(\.name) == ["Novels"])
        try mac2.kinds { try $0.delete(kind.id) }
        _ = try await mac2.sync.sync(combineTags: false)
        _ = try await mac1.sync.sync(combineTags: false)
        #expect(try mac1.kinds { try $0.all() }.isEmpty)
        #expect(try mac1.item("b")?.title == "Book" && mac1.item("b")?.customTypeID == nil)
    }

    @Test func jobsAndEmbeddingTravelWithNewItems() async throws {
        try mac1.add("j", "Job")
        let vector = [Float](repeating: 0.5, count: EmbeddingConfig.dimension)
        try mac1.open { try $0.writer.write { db in
            try VectorStore.upsert(vector, forItem: "j", in: db)
            try EnrichmentQueue.enqueue(itemID: "j", kind: .aiTags, now: t(0), in: db)
        } }
        _ = try await mac1.sync.initialize()
        try mac2.add("other", "Other") // different rowids and job ids
        _ = try await mac2.sync.sync(combineTags: true)
        let embedding = try mac2.open { try $0.writer.read { try VectorStore.embedding(forItem: "j", in: $0) } }
        let jobs = try mac2.open { try $0.writer.read { try EnrichmentQueue.jobs(for: "j", in: $0) } }
        #expect(embedding == vector)
        #expect(jobs.map(\.kind) == [.aiTags])
    }

    @Test func backgroundJobsDontCountAsEdits() throws {
        try mac1.add("x", "X")
        try mac1.open { try $0.writer.write { try EnrichmentWorker.apply(EnrichmentResult(content: "ocr"), to: "x", now: t(60), in: $0) } }
        let item = try #require(try mac1.item("x"))
        #expect(item.content == "ocr" && item.updatedAt == t(0))
    }

    @Test func v3LibraryUpgradesOnInit() async throws {
        let old = try TempDir()
        let paths = try AppPaths(baseDirectory: old.url).ensureDirectories()
        let db = try AppDatabase.open(at: paths.databaseURL, upTo: AppDatabase.schemaV3)
        _ = try ItemRepository(database: db).insert(Item(id: "v3", type: .text, title: "From v3", createdAt: t(0)))
        try db.writer.close()
        _ = try await LibrarySync(paths: paths, remote: store).initialize()
        _ = try await mac2.sync.sync(combineTags: true)
        #expect(try mac2.titles() == ["From v3"])
    }
}
