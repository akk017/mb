import Foundation
import Testing
@testable import MiniBrainCore

/// Against the real Firebase database, in a path of its own that is removed
/// afterwards. Runs only when MB_FIREBASE_TEST_KEY names a key file.
@Suite("Live sync over Firebase", .tags(.integration), .enabled(if: ProcessInfo.processInfo.environment["MB_FIREBASE_TEST_KEY"] != nil))
struct LiveFirebaseTests {
    @Test(.timeLimit(.minutes(1))) func twoLibrariesShareChangesLive() async throws {
        let key = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MB_FIREBASE_TEST_KEY"])))
        let path = "_test/\(UUID().uuidString)"
        let bucketDir = try TempDir(), dir1 = try TempDir(), dir2 = try TempDir()
        let bucket = FolderRemoteStore(root: bucketDir.url)
        func library(_ dir: TempDir, _ name: String) throws -> (AppDatabase, LiveSync, BlobStore) {
            let paths = try AppPaths(baseDirectory: dir.url).ensureDirectories()
            let db = try AppDatabase.open(at: paths.databaseURL)
            let live = try FirebaseLiveStore(keyData: key, path: path)
            return (db, LiveSync(paths: paths, database: db, device: name) { (live, bucket) }, BlobStore(directory: paths.blobsDirectory))
        }
        let (db1, sync1, blobs1) = try library(dir1, "one"), (db2, sync2, blobs2) = try library(dir2, "two")
        let repo1 = ItemRepository(database: db1), repo2 = ItemRepository(database: db2)
        func wait(_ what: String, _ body: () async throws -> Bool) async throws {
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .seconds(12) {
                if try await body() { print("MEASURED \(what): \(ContinuousClock.now - start)"); return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("timed out: \(what); \(await sync1.status) / \(await sync2.status)")
        }
        do {
            await sync1.start(); await sync2.start()
            try await wait("connect") { let a = await sync1.status, b = await sync2.status; return a == .live && b == .live }
            let id = UUID().uuidString
            _ = try repo1.insert(Item(id: id, type: .text, title: "Désk 🪑", note: "a.b/c#[x]$", meta: ["a.b/c": 1, "empty": .array([])], createdAt: Date()))
            try repo1.attachTag("wal.nut", to: id)
            try await wait("add") { try repo2.fetch(id) != nil }
            #expect(try repo2.fetch(id) == repo1.fetch(id))
            #expect(try repo2.tags(for: id) == repo1.tags(for: id))
            _ = try repo2.modify(id) { $0.title = "Edited" }
            try await wait("edit back") { try repo1.fetch(id)?.title == "Edited" }
            let hash = try blobs1.store(Data("png".utf8), fileExtension: "png").hash
            let photo = UUID().uuidString
            _ = try repo1.insert(Item(id: photo, type: .image, title: "Photo", blobHash: hash, createdAt: Date()))
            try await wait("photo") { try repo2.fetch(photo) != nil && blobs2.exists(hash) }

            // Away for a while: catches up, including deletes.
            await sync2.stop()
            _ = try repo1.deletePermanently([id], blobs: nil)
            _ = try repo2.modify(photo) { $0.title = "Renamed offline" }
            try await Task.sleep(for: .seconds(2))
            await sync2.start()
            try await wait("catch-up") { try repo2.fetch(id) == nil && repo1.fetch(photo)?.title == "Renamed offline" }
            #expect(try repo1.fetchAll().map(\.id) == [photo])
            #expect(try repo2.fetchAll().map(\.id) == [photo])
            try await FirebaseLiveStore(keyData: key, path: path).pruneLog(before: 0)
        } catch { Issue.record(error) }
        await sync1.stop(); await sync2.stop()
        try await FirebaseLiveStore(keyData: key, path: path).removeAll()
        #expect(try await FirebaseLiveStore(keyData: key, path: path).fileNames().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aWholeLibraryArrives() async throws {
        let key = try Data(contentsOf: URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MB_FIREBASE_TEST_KEY"])))
        let path = "_test/\(UUID().uuidString)"
        let store = try FirebaseLiveStore(keyData: key, path: path)
        let bucketDir = try TempDir(), dir1 = try TempDir(), dir2 = try TempDir()
        var repos: [ItemRepository] = [], syncs: [LiveSync] = []
        for dir in [dir1, dir2] {
            let paths = try AppPaths(baseDirectory: dir.url).ensureDirectories()
            let db = try AppDatabase.open(at: paths.databaseURL)
            repos.append(ItemRepository(database: db))
            syncs.append(LiveSync(paths: paths, database: db, device: dir.url.lastPathComponent) { (store, FolderRemoteStore(root: bucketDir.url)) })
        }
        for i in 0..<900 { _ = try repos[0].insert(Item(type: .text, title: "Item \(i)", content: String(repeating: "word ", count: 200), createdAt: Date())) }
        do {
            var start = ContinuousClock.now
            try await syncs[0].syncOnce()
            print("MEASURED send 900: \(ContinuousClock.now - start)")
            start = .now
            try await syncs[1].syncOnce()
            print("MEASURED receive 900: \(ContinuousClock.now - start)")
            #expect(try Set(repos[1].fetchAll().map(\.id)) == Set(repos[0].fetchAll().map(\.id)))
        } catch { Issue.record(error) }
        try await store.removeAll()
    }
}
