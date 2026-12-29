import Foundation
import Security

/// The Sync button (Mac and iOS Settings): merges this library with the one
/// in the fixed bucket through `LibrarySync`, the same engine as `mbtool sync`.
/// First run on an empty bucket uploads; otherwise download, merge, upload.
public enum CloudSync {
    public static let bucket = "akk017-minibrain"

    /// `<library>/sync/config.json`, shared with `mbtool`. Holds the key's
    /// path (Mac), never the key itself.
    public struct Config: Codable, Sendable {
        public var bucket: String
        public var key: String?
        public var firstSyncDone = false
        public var lastSync: Date?
    }

    public static func configURL(_ paths: AppPaths) -> URL {
        paths.baseDirectory.appendingPathComponent("sync/config.json")
    }

    public static func loadConfig(_ paths: AppPaths) -> Config? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Config.self, from: Data(contentsOf: configURL(paths)))
    }

    static func save(_ config: Config, _ paths: AppPaths) throws {
        let url = configURL(paths)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(config).write(to: url, options: .atomic)
    }

    /// Mac: where the Firebase key is looked for when none was imported.
    public static let firebaseKeyFile = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".config/minibrain/fb-akk017-minibrain.json")

    /// Keychain first, then a file: the one `mbtool` remembered (bucket) or
    /// `firebaseKeyFile`. One never stands in for the other.
    public static func keyData(_ paths: AppPaths, for key: SyncKey = .bucket, firebaseKeyFile: URL = firebaseKeyFile) -> Data? {
        if let data = ServiceAccountKeychain.load(key) { return data }
        switch key {
        case .firebase: return try? Data(contentsOf: firebaseKeyFile)
        case .bucket:
            guard let path = loadConfig(paths)?.key else { return nil }
            return try? Data(contentsOf: URL(fileURLWithPath: path))
        }
    }

    /// The service account's email, to show which key is in use.
    public static func keyEmail(_ paths: AppPaths, for key: SyncKey = .bucket) -> String? {
        keyData(paths, for: key).flatMap { try? JSONDecoder().decode(GoogleAuth.Key.self, from: $0).client_email }
    }

    /// One sync. `remote` is for tests; by default the bucket above.
    public static func run(paths: AppPaths, remote: (any RemoteStore)? = nil,
                           progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> LibrarySync.Outcome {
        let store: any RemoteStore
        if let remote {
            store = remote
        } else {
            guard let key = keyData(paths) else { throw SyncError.badKey("none yet. Import the service account JSON key in Settings.") }
            store = try GCSRemoteStore(bucket: bucket, keyData: key)
        }
        var config = loadConfig(paths) ?? Config(bucket: bucket)
        // Tags are combined only on this library's first sync with the bucket.
        let combineTags = !(config.bucket == bucket && config.firstSyncDone)
        let sync = LibrarySync(paths: paths, remote: store, progress: progress)
        let outcome: LibrarySync.Outcome
        do {
            outcome = try await sync.sync(combineTags: combineTags)
        } catch SyncError.notInitialized {
            outcome = try await sync.initialize()
        }
        config.bucket = bucket
        config.firstSyncDone = true
        config.lastSync = Date()
        try save(config, paths)
        return outcome
    }
}

/// Sync uses two service accounts: one for the files in the bucket, one for
/// the live database.
public enum SyncKey: String, Sendable {
    /// Raw value = Keychain account name.
    case bucket = "service-account"
    case firebase = "firebase"
}

/// The service account keys in the Keychain (this device only).
public enum ServiceAccountKeychain {
    static let service = "app.minibrain.gcs"

    /// Validates and stores `data`; returns the service account email.
    @discardableResult
    public static func save(_ data: Data, as slot: SyncKey = .bucket) throws -> String {
        guard let key = try? JSONDecoder().decode(GoogleAuth.Key.self, from: data) else {
            throw SyncError.badKey("that file isn't a service account JSON key")
        }
        delete(slot)
        let attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: slot.rawValue,
            kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw SyncError.badKey("Keychain refused it (\(status))") }
        return key.client_email
    }

    public static func load(_ slot: SyncKey = .bucket) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: slot.rawValue,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    public static func delete(_ slot: SyncKey = .bucket) {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: slot.rawValue]
        SecItemDelete(query as CFDictionary)
    }
}
