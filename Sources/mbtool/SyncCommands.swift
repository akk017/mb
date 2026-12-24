import AppKit
import Foundation
import MiniBrainCore

/// `mbtool init` and `mbtool sync`.
enum SyncCommands {
    static let usage = """
        usage:
          mbtool init --bucket <name> --key <service-account.json>   first Mac: upload its library
          mbtool sync --bucket <name> --key <service-account.json>   other Mac, first time
          mbtool sync                                                afterwards (settings are remembered)

        options:
          --dry-run          sync only: show what would change, change nothing
          --library <folder> use another library folder

        """

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// Remembered in `<library>/sync/config.json`. Holds the key's path, not the key.
    struct Config: Codable {
        var bucket: String
        var key: String?
        var firstSyncDone = false
    }

    static func run(_ command: String, _ args: [String]) async throws {
        var options: [String: String] = [:]
        var dryRun = false
        var rest = args[...]
        while let arg = rest.popFirst() {
            switch arg {
            case "--dry-run": dryRun = true
            case "--bucket", "--key", "--library":
                guard let value = rest.popFirst() else { throw Failure(description: "\(arg) needs a value") }
                options[arg] = value
            default: throw Failure(description: "unknown option \(arg)\n\n\(usage)")
            }
        }
        if dryRun, command == "init" { throw Failure(description: "--dry-run works with sync only") }

        let appLibrary = try AppPaths(baseDirectory: appLibraryFolder())
        let paths = try options["--library"].map { try AppPaths(baseDirectory: absolute($0)) } ?? appLibrary
        guard FileManager.default.fileExists(atPath: paths.databaseURL.path) else {
            throw Failure(description: "No library at \(paths.baseDirectory.path)")
        }
        // An open window could save an old copy of an item over the merged one.
        let same = paths.baseDirectory.resolvingSymlinksInPath().path == appLibrary.baseDirectory.resolvingSymlinksInPath().path
        if same, !dryRun, !NSRunningApplication.runningApplications(withBundleIdentifier: "app.minibrain.MiniBrain").isEmpty {
            throw Failure(description: "MiniBrain is open. Quit it, then run this again.")
        }

        let configURL = paths.baseDirectory.appendingPathComponent("sync/config.json")
        let saved = try? JSONDecoder().decode(Config.self, from: Data(contentsOf: configURL))
        guard let bucket = options["--bucket"] ?? saved?.bucket else { throw Failure(description: "--bucket is needed the first time\n\n\(usage)") }
        var config = Config(bucket: bucket, key: options["--key"].map { absolute($0).path } ?? saved?.key)
        config.firstSyncDone = saved?.bucket == bucket && saved?.firstSyncDone == true

        let remote: any RemoteStore
        if bucket.hasPrefix("file://"), let url = URL(string: bucket) {
            remote = FolderRemoteStore(root: url)
        } else {
            guard let key = config.key else { throw Failure(description: "--key is needed the first time\n\n\(usage)") }
            let name = bucket.replacingOccurrences(of: "gs://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // STORAGE_EMULATOR_HOST: the usual variable for a local test server.
            let emulator = ProcessInfo.processInfo.environment["STORAGE_EMULATOR_HOST"]
            remote = try GCSRemoteStore(bucket: name, keyFile: URL(fileURLWithPath: key), endpoint: emulator ?? "https://storage.googleapis.com")
        }
        let sync = LibrarySync(paths: paths, remote: remote, progress: { print($0 + "…") })

        let outcome: LibrarySync.Outcome
        if command == "init" {
            outcome = try await sync.initialize()
        } else {
            outcome = try await sync.sync(combineTags: !config.firstSyncDone, dryRun: dryRun)
        }
        if !dryRun {
            if command == "sync" { config.firstSyncDone = true }
            try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(config).write(to: configURL, options: .atomic)
        }
        show(outcome, command: command, dryRun: dryRun, log: sync.logURL)
    }

    private static func show(_ outcome: LibrarySync.Outcome, command: String, dryRun: Bool, log: URL) {
        let r = outcome.report
        if command == "init" {
            print("Uploaded. Now run `mbtool sync` on the other Mac.")
        } else {
            for e in r.entries { print("  \(e.action.rawValue.uppercased())  \(e.title)  (\(e.reason))") }
            print("""
                \(dryRun ? "Dry run, nothing changed. Would be:" : "Done:")
                  created here       \(r.count(.create))
                  updated here       \(r.count(.update))
                  deleted here       \(r.count(.delete))
                  kept this Mac's    \(r.count(.keepLocal))
                  only on this Mac   \(r.localOnly)
                  same on both       \(r.unchanged)
                """)
            if !dryRun {
                print(outcome.uploaded ? "Merged library uploaded." : "The bucket was already up to date.")
                if !r.entries.isEmpty { print("Log: \(log.path)") }
                if let backup = outcome.backup { print("Backup: \(backup.path)") }
            }
        }
        if !outcome.missingFiles.isEmpty {
            print("Warning: \(outcome.missingFiles.count) file(s) weren't found; their items are kept without them:")
            for hash in outcome.missingFiles { print("  \(hash)") }
        }
    }

    /// Same order as the app: MINIBRAIN_DATA_DIR, Settings › Storage, default.
    private static func appLibraryFolder() -> URL? {
        if let env = ProcessInfo.processInfo.environment["MINIBRAIN_DATA_DIR"], !env.isEmpty { return URL(fileURLWithPath: env, isDirectory: true) }
        if let path = UserDefaults(suiteName: "app.minibrain.MiniBrain")?.string(forKey: "libraryPath"), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    private static func absolute(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
}
