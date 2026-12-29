import Foundation
import Security

/// Signs in to Google with a service account key (JWT → access token).
/// Shared by the bucket (`GCSRemoteStore`) and the live database
/// (`FirebaseLiveStore`); only the scopes differ.
public actor GoogleAuth {
    public struct Key: Decodable, Sendable {
        public let client_email: String
        let private_key: String
        let token_uri: String
    }

    private let key: Key
    private let scopes: String
    private let signingKey: SecKey
    private let session: URLSession
    private var token: (value: String, expires: Date)?

    public init(keyData data: Data, scopes: [String], session: URLSession) throws {
        guard let key = try? JSONDecoder().decode(Key.self, from: data) else {
            throw SyncError.badKey("not a service account JSON key")
        }
        self.key = key
        self.scopes = scopes.map { "https://www.googleapis.com/auth/" + $0 }.joined(separator: " ")
        self.session = session
        signingKey = try Self.privateKey(pem: key.private_key)
    }

    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Next use signs in again (the server said the token is no longer valid).
    public func forgetToken() { token = nil }

    public func accessToken() async throws -> String {
        if let token, token.expires > Date().addingTimeInterval(120) { return token.value }
        struct Reply: Decodable { let access_token: String; let expires_in: Double }
        let now = Int(Date().timeIntervalSince1970)
        let claims: [String: Any] = [
            "iss": key.client_email, "aud": key.token_uri, "iat": now, "exp": now + 3600,
            "scope": scopes,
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
