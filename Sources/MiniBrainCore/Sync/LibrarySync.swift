import Foundation
import GRDB

/// `mbtool init` / `mbtool sync`: one `brain.db` plus its files in a bucket.
///
/// `brain.db` is never replaced locally. A download is merged into it in one
/// transaction, then the merged library is uploaded, but only if nobody else
/// uploaded in between.
public struct LibrarySync: Sendable {
    public static let databaseName = "brain.db"

    public let paths: AppPaths
    public let remote: any RemoteStore
    public let clock: any Clock
    public let progress: @Sendable (String) -> Void

    public init(paths: AppPaths, remote: any RemoteStore, clock: any Clock = SystemClock(),
                progress: @escaping @Sendable (String) -> Void = { _ in }) {
        self.paths = paths
        self.remote = remote
        self.clock = clock
        self.progress = progress
    }

    public var syncDirectory: URL { paths.baseDirectory.appendingPathComponent("sync", isDirectory: true) }
    public var logURL: URL { syncDirectory.appendingPathComponent("log.jsonl") }
    private var blobs: BlobStore { BlobStore(directory: paths.blobsDirectory) }

    public struct Outcome: Sendable, Equatable {
        public var report = MergeReport()
        public var uploaded = false
        public var backup: URL?
        /// Files an item refers to that couldn't be found.
        public var missingFiles: [String] = []
    }

    // MARK: - init

    /// First upload. Refuses when the bucket already has a library.
    public func initialize() async throws -> Outcome {
        try await withTempDirectory { temp in
            if try await remote.download(Self.databaseName, to: temp.appendingPathComponent("existing.db")) != nil {
                throw SyncError.alreadyInitialized
            }
            try backUp()
            try migrateLocal()
            var outcome = Outcome()
            outcome.missingFiles = try await push(temp, generation: 0, conflict: .alreadyInitialized)
            outcome.uploaded = true
            return outcome
        }
    }

    // MARK: - sync

    /// `combineTags`: true on a Mac's first sync (see `LibraryMerger`).
    /// `dryRun` reports what would happen; nothing changes anywhere.
    public func sync(combineTags: Bool, dryRun: Bool = false) async throws -> Outcome {
        for attempt in 1... {
            do { return try await syncOnce(combineTags: combineTags, dryRun: dryRun) }
            catch SyncError.remoteChanged where attempt < 3 { progress("The other Mac uploaded meanwhile; merging again") }
        }
        fatalError("unreachable")
    }

    private func syncOnce(combineTags: Bool, dryRun: Bool) async throws -> Outcome {
        try await withTempDirectory { temp in
            progress("Downloading the library from the bucket")
            let remoteFile = temp.appendingPathComponent("remote.db")
            guard let generation = try await remote.download(Self.databaseName, to: remoteFile) else { throw SyncError.notInitialized }
            try Self.checkVersion(remoteFile, name: "The library in the bucket")
            let theirs = try AppDatabase.openSingleFile(at: remoteFile)

            // Rehearse on a copy: shows the plan and which files are needed.
            let rehearsalFile = temp.appendingPathComponent("rehearsal.db")
            try snapshot(to: rehearsalFile)
            let rehearsal = try AppDatabase.openSingleFile(at: rehearsalFile)
            var outcome = Outcome()
            outcome.report = try merge(theirs, into: rehearsal, combineTags: combineTags, log: false)
            try rehearsal.writer.close()
            if dryRun { return outcome }

            // Files first, so no item ever arrives without its file.
            outcome.missingFiles = try await fetchFiles(outcome.report.neededFiles, temp: temp)

            if outcome.report.localChanged {
                outcome.backup = try backUp()
            }
            let local = try migrateLocal()
            outcome.report = try merge(theirs, into: local, combineTags: combineTags, log: true)
            for hash in outcome.report.releasedFiles { _ = try? blobs.deleteIfUnreferenced(hash, database: local) }
            try local.writer.close()

            if outcome.report.remoteOutdated {
                outcome.missingFiles += try await push(temp, generation: generation, conflict: .remoteChanged)
                outcome.uploaded = true
            }
            return outcome
        }
    }

    /// One transaction: everything (log included) or nothing.
    private func merge(_ theirs: AppDatabase, into ours: AppDatabase, combineTags: Bool, log: Bool) throws -> MergeReport {
        let now = clock.now
        return try theirs.writer.read { remote in
            try ours.writer.write { db in
                let report = try LibraryMerger.merge(remote: remote, into: db, combineTags: combineTags, now: now)
                if log { try Self.append(report.entries, to: logURL) }
                return report
            }
        }
    }

    // MARK: - Files

    private func fetchFiles(_ hashes: Set<String>, temp: URL) async throws -> [String] {
        let wanted = hashes.filter { !blobs.exists($0) }.sorted()
        guard !wanted.isEmpty else { return [] }
        let names = try await remoteFiles()
        var missing: [String] = []
        for (i, hash) in wanted.enumerated() {
            progress("Downloading file \(i + 1) of \(wanted.count)")
            let file = temp.appendingPathComponent("file")
            guard let name = names[hash], try await remote.download(name, to: file) != nil else { missing.append(hash); continue }
            let data = try Data(contentsOf: file)
            guard BlobStore.hash(of: data) == hash else { throw SyncError.corruptDownload(name) }
            try blobs.store(data, fileExtension: (name as NSString).pathExtension)
        }
        return missing
    }

    /// Uploads missing files, then the database last, so an interrupted
    /// upload never leaves a database pointing at files that aren't there.
    private func push(_ temp: URL, generation: Int64, conflict: SyncError) async throws -> [String] {
        let file = temp.appendingPathComponent("upload.db")
        try? FileManager.default.removeItem(at: file)
        try snapshot(to: file)
        let hashes = try await DatabaseQueue(path: file.path).read { db in
            try String.fetchSet(db, sql: """
                SELECT blob_hash FROM items WHERE blob_hash IS NOT NULL
                UNION SELECT json_extract(meta, '$.preview_blob') FROM items WHERE json_extract(meta, '$.preview_blob') IS NOT NULL
                """)
        }
        let present = try await remoteFiles()
        let wanted = hashes.filter { present[$0] == nil }.sorted()
        var missing: [String] = []
        for (i, hash) in wanted.enumerated() {
            progress("Uploading file \(i + 1) of \(wanted.count)")
            guard let url = blobs.url(for: hash) else { missing.append(hash); continue }
            do { try await remote.upload(url, as: "blobs/\(hash.prefix(2))/\(url.lastPathComponent)", ifGeneration: 0) }
            catch SyncError.remoteChanged {} // already there: same name, same bytes
        }
        progress("Uploading the library")
        do { try await remote.upload(file, as: Self.databaseName, ifGeneration: generation) }
        catch SyncError.remoteChanged { throw conflict }
        return missing
    }

    /// hash → object name
    private func remoteFiles() async throws -> [String: String] {
        Dictionary(try await remote.list(prefix: "blobs/").map { (String(($0 as NSString).lastPathComponent.prefix(64)), $0) },
                   uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Local database

    /// Consistent single-file copy (WAL included), without migrating the original.
    private func snapshot(to file: URL) throws {
        try Self.checkVersion(paths.databaseURL, name: "This Mac's library")
        let source = try DatabaseQueue(path: paths.databaseURL.path, configuration: AppDatabase.makeConfiguration())
        let copy = try DatabaseQueue(path: file.path)
        try source.backup(to: copy)
        try copy.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = DELETE") }
        try copy.close()
        try source.close()
    }

    @discardableResult
    private func migrateLocal() throws -> AppDatabase { try AppDatabase.open(at: paths.databaseURL) }

    @discardableResult
    private func backUp() throws -> URL {
        let directory = paths.baseDirectory.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = clock.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)).replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("brain-before-sync-\(stamp).db")
        try snapshot(to: url)
        return url
    }

    private static func checkVersion(_ file: URL, name: String) throws {
        let queue = try DatabaseQueue(path: file.path, configuration: AppDatabase.makeConfiguration())
        defer { try? queue.close() }
        if try queue.read({ try AppDatabase.migrator.hasBeenSuperseded($0) }) { throw SyncError.newerSchema(name) }
    }

    // MARK: - Log

    static func append(_ entries: [SyncLogEntry], to logURL: URL) throws {
        guard !entries.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for entry in entries { data += try encoder.encode(entry) + Data("\n".utf8) }
        let fm = FileManager.default
        try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logURL.path) {
            // Holds item contents: readable by this user only.
            guard fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private func withTempDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mbtool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body(url)
    }
}
