import Foundation
import Security

/// Google Cloud Storage over its JSON API, signed in with a service account key.
public actor GCSRemoteStore: RemoteStore {
    public struct Key: Decodable, Sendable {
        public let client_email: String
        let private_key: String
        let token_uri: String
    }

    private let bucket: String
    private let key: Key
    private let signingKey: SecKey
    private let endpoint: String
    private let session: URLSession
    private var token: (value: String, expires: Date)?

    /// `endpoint` can point at a local emulator.
    public init(bucket: String, keyFile: URL, endpoint: String = "https://storage.googleapis.com") throws {
        guard let data = try? Data(contentsOf: keyFile) else { throw SyncError.badKey("can't read \(keyFile.path)") }
        try self.init(bucket: bucket, keyData: data, endpoint: endpoint)
    }

    /// Key JSON in memory (from the Keychain).
    public init(bucket: String, keyData data: Data, endpoint: String = "https://storage.googleapis.com") throws {
        guard let key = try? JSONDecoder().decode(Key.self, from: data) else {
            throw SyncError.badKey("not a service account JSON key")
        }
        self.bucket = bucket
        self.key = key
        self.endpoint = endpoint
        signingKey = try Self.privateKey(pem: key.private_key)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        session = URLSession(configuration: config)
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

    // MARK: - Sign-in (JWT → access token)

    private func authorized(_ url: String) async throws -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        return request
    }

    private func accessToken() async throws -> String {
        if let token, token.expires > Date().addingTimeInterval(120) { return token.value }
        struct Reply: Decodable { let access_token: String; let expires_in: Double }
        let now = Int(Date().timeIntervalSince1970)
        let claims: [String: Any] = [
            "iss": key.client_email, "aud": key.token_uri, "iat": now, "exp": now + 3600,
            "scope": "https://www.googleapis.com/auth/devstorage.read_write",
        ]
        let head = Self.base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
        let unsigned = head + "." + Self.base64URL(try JSONSerialization.data(withJSONObject: claims))
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(signingKey, .rsaSignatureMessagePKCS1v15SHA256, Data(unsigned.utf8) as CFData, &error) as Data? else {
            throw SyncError.badKey("can't sign with it: \(error!.takeRetainedValue())")
        }
        guard let url = URL(string: key.token_uri) else { throw SyncError.badKey("bad token_uri") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=\(unsigned).\(Self.base64URL(signature))".utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as! HTTPURLResponse).statusCode
        guard status == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw SyncError.http(status, "sign-in failed: " + String(decoding: data.prefix(400), as: UTF8.self))
        }
        token = (reply.access_token, Date().addingTimeInterval(reply.expires_in))
        return reply.access_token
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Google keys are PKCS#8; Security wants the PKCS#1 key inside.
    static func privateKey(pem: String) throws -> SecKey {
        let body = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body), let pkcs1 = pkcs1(fromPKCS8: [UInt8](der)) else {
            throw SyncError.badKey("private_key can't be read")
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes, nil) else {
            throw SyncError.badKey("private_key isn't an RSA key")
        }
        return key
    }

    /// SEQUENCE { INTEGER version, SEQUENCE algorithm, OCTET STRING key }.
    private static func pkcs1(fromPKCS8 der: [UInt8]) -> [UInt8]? {
        func element(_ tag: UInt8, at i: Int) -> Range<Int>? {
            guard i + 1 < der.count, der[i] == tag else { return nil }
            var length = Int(der[i + 1]), start = i + 2
            if length & 0x80 != 0 {
                let n = length & 0x7F
                guard (1...4).contains(n), start + n <= der.count else { return nil }
                length = der[start..<start + n].reduce(0) { $0 << 8 | Int($1) }
                start += n
            }
            return start + length <= der.count ? start..<start + length : nil
        }
        guard let outer = element(0x30, at: 0), let version = element(0x02, at: outer.lowerBound),
              let algorithm = element(0x30, at: version.upperBound), let key = element(0x04, at: algorithm.upperBound) else { return nil }
        return Array(der[key])
    }
}
