import Foundation

/// The live database on Firebase Realtime Database, over its REST API:
/// a server-sent-events stream in, one PATCH per push out.
///
///     /v1/records/<UUID>          LiveRecord; .priority = server time
///     /v1/files/<hash>            "<hash>.<ext>" of files in the bucket
///     /v1/log/<ms>_<UUID>         LiveLogEntry
public final class FirebaseLiveStore: LiveStore {
    public static let url = "https://fb-akk017-minibrain-default-rtdb.asia-southeast1.firebasedatabase.app"

    private let root: String
    private let auth: GoogleAuth
    private let session: URLSession

    /// `path`: tests use one of their own.
    public init(keyData: Data, url: String = FirebaseLiveStore.url, path: String = "v1") throws {
        root = "\(url)/\(path)"
        let config = URLSessionConfiguration.ephemeral
        // The server says something every 30 s: silence means the line is dead.
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 86_400
        session = URLSession(configuration: config, delegate: KeepAuthorization(), delegateQueue: nil)
        auth = try GoogleAuth(keyData: keyData, scopes: ["userinfo.email", "firebase.database"], session: session)
    }

    deinit { session.invalidateAndCancel() }

    public func changes(since: Int64) -> AsyncThrowingStream<[String: LiveRecord], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do { try await self.follow(since: since) { continuation.yield($0) }; continuation.finish(throwing: URLError(.networkConnectionLost)) }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func follow(since: Int64, _ yield: ([String: LiveRecord]) -> Void) async throws {
        var request = try await request("GET", "records", ["orderBy": "\"$priority\"", "startAt": "\(since)"])
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var body = ""
            for try await line in bytes.lines { body += line }
            if status == 401 { await auth.forgetToken() }
            throw SyncError.live(status, String(body.prefix(400)))
        }
        var event = ""
        for try await line in bytes.lines {
            if line.hasPrefix("event:") {
                event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                if event == "auth_revoked" { await auth.forgetToken() }
                var change = try Self.parse(event: event, data: String(line.dropFirst(5)))
                for id in change.refetch {
                    if let record = Self.record(try await json("GET", "records/\(id)")) { change.records[id] = record }
                }
                if event == "put" || !change.records.isEmpty { yield(change.records) }
            }
        }
    }

    /// `refetch`: records of which only a part was sent.
    static func parse(event: String, data: String) throws -> (records: [String: LiveRecord], refetch: Set<String>) {
        switch event {
        case "put", "patch": break
        case "auth_revoked": throw expired
        case "cancel": throw SyncError.live(403, "reading was refused")
        default: return ([:], []) // keep-alive
        }
        guard let body = try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any], let path = body["path"] as? String else {
            throw SyncError.live(200, "unreadable event")
        }
        let parts = path.split(separator: "/").map(String.init)
        var records: [String: LiveRecord] = [:], refetch = Set<String>()
        func take(_ id: String, _ value: Any?) {
            if let record = record(value) { records[id] = record } else if !(value is NSNull) { refetch.insert(id) }
        }
        if let id = parts.first {
            if parts.count == 1, event == "put" { take(id, body["data"]) } else { refetch.insert(id) }
        } else {
            for (key, value) in body["data"] as? [String: Any] ?? [:] {
                let id = String(key.split(separator: "/").first ?? "")
                if id == key { take(id, value) } else { refetch.insert(id) }
            }
        }
        return (records, refetch)
    }

    /// Signing in again fixes this one, so it isn't a refusal (401).
    private static let expired = SyncError.live(0, "the sign-in expired")

    private static func record(_ value: Any?) -> LiveRecord? {
        guard let value = value as? [String: Any], let version = value["v"] as? NSNumber, let payload = value["p"] as? String else { return nil }
        return LiveRecord(version: version.int64Value, deleted: value["d"] as? Bool ?? false, payload: payload, at: (value["at"] as? NSNumber)?.int64Value)
    }

    public func write(_ write: LiveWrite) async throws {
        let now = [".sv": "timestamp"]
        var body: [String: Any] = [:]
        for (id, r) in write.records {
            var value: [String: Any] = ["v": r.version, "p": r.payload, "at": now, ".priority": now]
            if r.deleted { value["d"] = true }
            body["records/\(id)"] = value
        }
        for (key, entry) in write.log { body["log/\(key)"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) }
        for (hash, name) in write.files { body["files/\(hash)"] = name }
        _ = try await json("PATCH", "", ["print": "silent"], body: body)
    }

    public func fileNames() async throws -> [String: String] {
        try await json("GET", "files") as? [String: String] ?? [:]
    }

    public func pruneLog(before ms: Int64) async throws {
        let old = try await json("GET", "log", ["orderBy": "\"$key\"", "endAt": "\"\(ms)\""]) as? [String: Any] ?? [:]
        guard !old.isEmpty else { return }
        _ = try await json("PATCH", "log", ["print": "silent"], body: old.mapValues { _ in NSNull() })
    }

    /// Tests: clears the test path.
    func removeAll() async throws { _ = try await json("DELETE", "") }

    // MARK: - HTTP

    private func request(_ method: String, _ path: String, _ query: [String: String] = [:]) async throws -> URLRequest {
        var url = root + (path.isEmpty ? "" : "/" + path) + ".json"
        if !query.isEmpty { url += "?" + query.map { "\($0)=\(GCSRemoteStore.escape($1))" }.sorted().joined(separator: "&") }
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        return try await auth.authorize(request)
    }

    private func json(_ method: String, _ path: String, _ query: [String: String] = [:], body: [String: Any]? = nil) async throws -> Any {
        var request = try await request(method, path, query)
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 204 else {
            if status == 401 { await auth.forgetToken() }
            throw SyncError.live(status, String(decoding: data.prefix(400), as: UTF8.self))
        }
        return data.isEmpty ? NSNull() : try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    }

    /// Streams are redirected to the server holding the database; URLSession
    /// drops the sign-in on the way.
    private final class KeepAuthorization: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            var request = request
            if let host = request.url?.host, request.url?.scheme == "https",
               host.hasSuffix(".firebasedatabase.app") || host.hasSuffix(".firebaseio.com") {
                request.setValue(task.originalRequest?.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
            }
            return request
        }
    }
}
