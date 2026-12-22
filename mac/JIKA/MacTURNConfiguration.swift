import CryptoKit
import Foundation

/// Secrets belong to the receiving Mac. The WebRTC layer only sees TURNServer.
enum MacTURNConfiguration: Codable, Equatable, Sendable {
    case cloudflare(keyID: String, secret: String)
    case sharedSecret(urls: [String], secret: String)
    case fixed(TURNServer)

    // Per-attempt credentials, long enough for a workday. coturn and Cloudflare
    // use the same lifetime. Every new connection gets fresh credentials.
    static let lifetime = 86_400

    func validate() throws {
        switch self {
        case .cloudflare(let id, let secret):
            guard (1...128).contains(id.utf8.count), id.allSatisfy({
                $0.isASCII && ($0.isNumber || $0.isLetter || $0 == "-" || $0 == "_")
            }), (1...512).contains(secret.utf8.count), secret.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw TURNError.invalidCredentials }
        case .sharedSecret(let urls, let secret):
            try TURNServer.validateURLs(urls)
            guard TURNServer.validField(secret) else { throw TURNError.invalidCredentials }
        case .fixed(let server):
            _ = try server.validated()
        }
    }

    func issue(now: Date = .now, nonce: UUID = UUID()) async throws -> TURNServer {
        try validate()
        switch self {
        case .cloudflare(let id, let secret):
            return try await CloudflareTURN.generate(keyID: id, secret: secret)
        case .sharedSecret(let urls, let secret):
            // TURN REST API (coturn --use-auth-secret and eturnal).
            let username = "\(Int(now.timeIntervalSince1970) + Self.lifetime):\(nonce.uuidString)"
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(username.utf8),
                                                             using: SymmetricKey(data: Data(secret.utf8)))
            return TURNServer(urls: urls, username: username, credential: Data(mac).base64EncodedString())
        case .fixed(let server):
            return server
        }
    }
}

enum CloudflareTURN {
    private struct Response: Decodable {
        struct Server: Decodable {
            let urls: [String]
            let username: String?
            let credential: String?
        }
        let iceServers: [Server]
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func request(keyID: String, secret: String) throws -> URLRequest {
        try MacTURNConfiguration.cloudflare(keyID: keyID, secret: secret).validate()
        let endpoint = "https://rtc.live.cloudflare.com/v1/turn/keys/\(keyID)/credentials/generate-ice-servers"
        guard let url = URL(string: endpoint) else { throw TURNError.invalidCredentials }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["ttl": MacTURNConfiguration.lifetime])
        return request
    }

    static func parse(_ data: Data, status: Int) throws -> TURNServer {
        if status == 401 || status == 403 || status == 404 { throw TURNError.authorization }
        guard (200...299).contains(status), data.count <= 16_384,
              let response = try? JSONDecoder().decode(Response.self, from: data) else { throw TURNError.unavailable }
        // Ignore the STUN entry. It must not override the user's STUN settings.
        for item in response.iceServers {
            guard let username = item.username, let credential = item.credential else { continue }
            let urls = item.urls.filter { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") }
            guard !urls.isEmpty, urls.allSatisfy({ url in
                url.drop(while: { $0 != ":" }).dropFirst().prefix(while: { $0 != ":" && $0 != "?" }) == "turn.cloudflare.com"
            }) else { throw TURNError.unavailable }
            return try TURNServer(urls: urls, username: username, credential: credential).validated()
        }
        throw TURNError.unavailable
    }

    static func generate(keyID: String, secret: String) async throws -> TURNServer {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let request = try request(keyID: keyID, secret: secret)
            let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect())
            guard let http = response as? HTTPURLResponse else { throw TURNError.unavailable }
            var body = Data()
            for try await byte in bytes {
                guard body.count < 16_384 else { throw TURNError.unavailable }
                body.append(byte)
            }
            return try parse(body, status: http.statusCode)
        } catch let error as TURNError {
            throw error
        } catch {
            try Task.checkCancellation()
            // URLSession errors can include request metadata. Never log or display it.
            throw TURNError.unavailable
        }
    }
}

@MainActor
struct MacTURNStore {
    private let defaults: UserDefaults
    private let vault: ProtectedTrustStore
    private static let enabledKey = "turn.enabled"
    private static let revisionKey = "turn.configuration"
    private let account = "receiver"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let service = (Bundle.main.bundleIdentifier ?? "JIKA") + ".turn"
        vault = defaults === UserDefaults.standard ? ProtectedTrustStore(service: service) :
            ProtectedTrustStore.testing(defaults: defaults, namespace: service)
    }

    var revision: String? { defaults.string(forKey: Self.revisionKey) }
    var enabled: Bool { revision != nil && defaults.bool(forKey: Self.enabledKey) }

    func load() throws -> MacTURNConfiguration? {
        guard revision != nil else { return nil }
        let data = try vault.read(account: account) { Data() }
        let config = try JSONDecoder().decode(MacTURNConfiguration.self, from: data)
        try config.validate()
        return config
    }

    func save(_ configuration: MacTURNConfiguration?, enabled: Bool) throws {
        try configuration?.validate()
        let data = try configuration.map { try JSONEncoder().encode($0) } ?? Data()
        _ = try vault.update(account: account, initial: { Data() }) { _ in data }
        defaults.set(configuration == nil ? nil : UUID().uuidString, forKey: Self.revisionKey)
        defaults.set(enabled && configuration != nil, forKey: Self.enabledKey)
    }

    func disable() {
        defaults.set(false, forKey: Self.enabledKey)
        if revision != nil { defaults.set(UUID().uuidString, forKey: Self.revisionKey) }
    }
}
