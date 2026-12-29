import Foundation

/// Where the shared copy lives. `generation` changes on every write, so a
/// write can be refused when someone else wrote first.
public protocol RemoteStore: Sendable {
    /// Downloads `name` to `file`; nil when it doesn't exist.
    func download(_ name: String, to file: URL) async throws -> Int64?
    /// `ifGeneration`: 0 = only create; otherwise must match the live one.
    /// Throws `SyncError.remoteChanged` when it doesn't.
    func upload(_ file: URL, as name: String, ifGeneration: Int64) async throws
    func list(prefix: String) async throws -> Set<String>
}

public enum SyncError: Error, Equatable, LocalizedError {
    case remoteChanged
    case alreadyInitialized
    case notInitialized
    case newerSchema(String)
    case badKey(String)
    case http(Int, String)
    /// The live database (Firebase).
    case live(Int, String)
    case corruptDownload(String)

    public var errorDescription: String? {
        switch self {
        case .remoteChanged: "The copy in the bucket changed during this sync. Run it again."
        case .alreadyInitialized: "The bucket already has a MiniBrain library. Run `mbtool sync` instead (init would replace it)."
        case .notInitialized: "The bucket has no MiniBrain library yet. Run `mbtool init` on the first Mac."
        case .newerSchema(let what): "\(what) was written by a newer MiniBrain. Update MiniBrain and mbtool on this Mac first."
        case .badKey(let why): "Service account key: \(why)"
        case .http(let status, let body): "Google Cloud Storage answered \(status): \(body)"
        case .live(401, _), .live(403, _): "Firebase refused this key. It needs the Firebase Realtime Database Admin role."
        case .live(let status, let body): "Firebase answered \(status): \(body)"
        case .corruptDownload(let name): "\(name) arrived damaged (checksum mismatch). Nothing was changed; run sync again."
        }
    }
}

/// A plain folder as the remote (tests, or a shared disk): `--bucket file:///path`.
/// The generation is kept next to the file.
public struct FolderRemoteStore: RemoteStore {
    public let root: URL
    public init(root: URL) { self.root = root }

    private func generation(_ name: String) -> Int64 {
        let file = root.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return 0 }
        let text = try? String(contentsOf: file.appendingPathExtension("generation"), encoding: .utf8)
        return text.flatMap(Int64.init) ?? 1
    }

    public func download(_ name: String, to file: URL) async throws -> Int64? {
        let current = generation(name)
        guard current > 0 else { return nil }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: root.appendingPathComponent(name), to: file)
        return current
    }

    public func upload(_ file: URL, as name: String, ifGeneration: Int64) async throws {
        let current = generation(name)
        guard current == ifGeneration else { throw SyncError.remoteChanged }
        let target = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: file).write(to: target, options: .atomic)
        try "\(current + 1)".write(to: target.appendingPathExtension("generation"), atomically: true, encoding: .utf8)
    }

    public func list(prefix: String) async throws -> Set<String> {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var names = Set<String>()
        while let url = e.nextObject() as? URL {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard !url.hasDirectoryPath, url.pathExtension != "generation", path.hasPrefix(base) else { continue }
            let name = String(path.dropFirst(base.count))
            if name.hasPrefix(prefix) { names.insert(name) }
        }
        return names
    }
}
