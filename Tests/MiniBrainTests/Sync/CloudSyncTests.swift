import Foundation
import GRDB
import Testing
@testable import MiniBrainCore

/// The in-app Sync button: CloudSync.run over a folder "bucket".
@Suite("Cloud sync button")
struct CloudSyncTests {
    private func library() throws -> (TempDir, AppPaths) {
        let dir = try TempDir()
        let paths = try AppPaths(baseDirectory: dir.url).ensureDirectories()
        let db = try AppDatabase.open(at: paths.databaseURL)
        try db.writer.close()
        return (dir, paths)
    }

    private func add(_ title: String, to paths: AppPaths) throws {
        let db = try AppDatabase.open(at: paths.databaseURL)
        defer { try? db.writer.close() }
        _ = try ItemRepository(database: db, clock: SystemClock()).insert(Item(type: .text, title: title, createdAt: Date()))
    }

    private func titles(_ paths: AppPaths) throws -> Set<String> {
        let db = try AppDatabase.open(at: paths.databaseURL)
        defer { try? db.writer.close() }
        return Set(try ItemRepository(database: db, clock: SystemClock()).fetchAll(includeTrashed: true).map(\.title))
    }

    @Test func firstSyncOnEmptyBucketUploadsThenOtherDeviceGetsIt() async throws {
        let bucket = try TempDir()
        let remote = FolderRemoteStore(root: bucket.url)
        let (macDir, mac) = try library()
        let (phoneDir, phone) = try library()
        _ = (macDir, phoneDir)
        try add("From Mac", to: mac)

        let first = try await CloudSync.run(paths: mac, remote: remote)
        #expect(first.uploaded)
        try add("From iPhone", to: phone)
        _ = try await CloudSync.run(paths: phone, remote: remote)
        _ = try await CloudSync.run(paths: mac, remote: remote)

        #expect(try titles(phone) == ["From Mac", "From iPhone"])
        #expect(try titles(mac) == ["From Mac", "From iPhone"])
    }

    @Test func remembersFirstSyncAndTime() async throws {
        let bucket = try TempDir()
        let (dir, paths) = try library()
        _ = dir
        _ = try await CloudSync.run(paths: paths, remote: FolderRemoteStore(root: bucket.url))
        let config = try #require(CloudSync.loadConfig(paths))
        #expect(config.bucket == CloudSync.bucket)
        #expect(config.firstSyncDone)
        #expect(config.lastSync != nil)
    }

    @Test func noKeyIsAClearError() async throws {
        let (dir, paths) = try library()
        _ = dir
        guard ServiceAccountKeychain.load() == nil else { return } // a real key on this Mac
        await #expect(throws: SyncError.self) { _ = try await CloudSync.run(paths: paths) }
    }

    @Test func keychainRejectsNonKeyJSON() {
        #expect(throws: SyncError.self) { try ServiceAccountKeychain.save(Data(#"{"hello":"world"}"#.utf8)) }
    }

    @Test func firebaseAndBucketEachUseTheirOwnKey() throws {
        guard ServiceAccountKeychain.load(.bucket) == nil, ServiceAccountKeychain.load(.firebase) == nil else { return } // real keys on this Mac
        let (dir, paths) = try library()
        let bucketFile = dir.url.appendingPathComponent("bucket.json"), firebaseFile = dir.url.appendingPathComponent("firebase.json")
        try Data("bucket".utf8).write(to: bucketFile)
        try FileManager.default.createDirectory(at: CloudSync.configURL(paths).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"bucket":"b","key":"\#(bucketFile.path)","firstSyncDone":true}"#.utf8).write(to: CloudSync.configURL(paths))

        #expect(CloudSync.keyData(paths, for: .bucket) == Data("bucket".utf8))
        #expect(CloudSync.keyData(paths, for: .firebase, firebaseKeyFile: firebaseFile) == nil) // never the bucket's
        try Data("firebase".utf8).write(to: firebaseFile)
        #expect(CloudSync.keyData(paths, for: .firebase, firebaseKeyFile: firebaseFile) == Data("firebase".utf8))
        #expect(CloudSync.keyData(paths, for: .bucket) == Data("bucket".utf8))
    }
}
