import Foundation

/// Google Cloud Storage over its JSON API, signed in with a service account key.
public actor GCSRemoteStore: RemoteStore {
    private let bucket: String
    private let auth: GoogleAuth
    private let endpoint: String
    private let session: URLSession

    /// `endpoint` can point at a local emulator.
    public init(bucket: String, keyFile: URL, endpoint: String = "https://storage.googleapis.com") throws {
        guard let data = try? Data(contentsOf: keyFile) else { throw SyncError.badKey("can't read \(keyFile.path)") }
        try self.init(bucket: bucket, keyData: data, endpoint: endpoint)
    }

    /// Key JSON in memory (from the Keychain).
    public init(bucket: String, keyData data: Data, endpoint: String = "https://storage.googleapis.com") throws {
        self.bucket = bucket
        self.endpoint = endpoint
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        session = URLSession(configuration: config)
        auth = try GoogleAuth(keyData: data, scopes: ["devstorage.read_write"], session: session)
    }

    // MARK: - RemoteStore

    public func download(_ name: String, to file: URL) async throws -> Int64? {
        for attempt in 1... {
            do {
                let request = try await authorized("\(endpoint)/storage/v1/b/\(Self.escape(bucket))/o/\(Self.escape(name))?alt=media")
                let (temp, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: temp) }
                let http = response as! HTTPURLResponse
                if http.statusCode == 404 {
                    let body = (try? String(contentsOf: temp, encoding: .utf8)) ?? ""
                    // A missing bucket is a setup mistake, not an empty library.
                    if body.localizedCaseInsensitiveContains("bucket does not exist") { throw SyncError.http(404, body) }
                    return nil
                }
                if http.statusCode != 200 {
                    throw SyncError.http(http.statusCode, String(((try? String(contentsOf: temp, encoding: .utf8)) ?? "").prefix(400)))
                }
                guard let generation = http.value(forHTTPHeaderField: "x-goog-generation").flatMap(Int64.init) else {
                    throw SyncError.http(200, "no x-goog-generation header")
                }
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: temp, to: file)
                return generation
            } catch { try await retryOrThrow(error, attempt: attempt) }
        }
        fatalError("unreachable")
    }

    public func upload(_ file: URL, as name: String, ifGeneration: Int64) async throws {
        for attempt in 1... {
            do {
                var request = try await authorized("\(endpoint)/upload/storage/v1/b/\(Self.escape(bucket))/o?uploadType=media&name=\(Self.escape(name))&ifGenerationMatch=\(ifGeneration)")
                request.httpMethod = "POST"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                let (data, response) = try await session.upload(for: request, fromFile: file)
                let status = (response as! HTTPURLResponse).statusCode
                if status == 412 { throw SyncError.remoteChanged }
                guard status == 200 else { throw SyncError.http(status, String(decoding: data.prefix(400), as: UTF8.self)) }
                return
            } catch { try await retryOrThrow(error, attempt: attempt) }
        }
    }

    public func list(prefix: String) async throws -> Set<String> {
        struct Page: Decodable {
            struct Object: Decodable { let name: String }
            let items: [Object]?
            let nextPageToken: String?
        }
        var names = Set<String>()
        var pageToken: String?
        repeat {
            var url = "\(endpoint)/storage/v1/b/\(Self.escape(bucket))/o?prefix=\(Self.escape(prefix))&fields=items(name),nextPageToken"
            if let pageToken { url += "&pageToken=\(Self.escape(pageToken))" }
            let page = try JSONDecoder().decode(Page.self, from: try await get(url))
            names.formUnion((page.items ?? []).map(\.name))
            pageToken = page.nextPageToken
        } while pageToken != nil
        return names
    }

    // MARK: - HTTP

    private func get(_ url: String) async throws -> Data {
        for attempt in 1... {
            do {
                let (data, response) = try await session.data(for: try await authorized(url))
                let status = (response as! HTTPURLResponse).statusCode
                guard status == 200 else { throw SyncError.http(status, String(decoding: data.prefix(400), as: UTF8.self)) }
                return data
            } catch { try await retryOrThrow(error, attempt: attempt) }
        }
        fatalError("unreachable")
    }

    /// Network errors, 429 and 5xx get two more tries; everything else is final.
    private func retryOrThrow(_ error: Error, attempt: Int) async throws {
        let transient: Bool = switch error {
        case SyncError.http(let status, _): status == 429 || status >= 500
        case is URLError: true
        default: false
        }
        guard transient, attempt < 3 else { throw error }
        try await Task.sleep(for: .seconds(attempt * 2))
    }

    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!
    }

    private func authorized(_ url: String) async throws -> URLRequest {
        try await auth.authorize(URLRequest(url: URL(string: url)!))
    }
}
