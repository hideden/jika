import Foundation
import Network

enum TURNError: LocalizedError, Equatable {
    case invalidServer, invalidCredentials, unavailable, authorization, allocation, negotiation

    var errorDescription: String? {
        switch self {
        case .invalidServer: L("turn.error.server")
        case .invalidCredentials: L("turn.error.credentials")
        case .unavailable: L("turn.error.unavailable")
        case .authorization: L("turn.error.authorization")
        case .allocation: L("turn.error.allocation")
        case .negotiation: L("turn.error.negotiation")
        }
    }
}

/// Only WebRTC credentials enter the bridge. Never put a provider key, shared
/// secret, account identifier or management URL in this type.
struct TURNServer: Codable, Equatable, Sendable {
    let urls: [String]
    let username: String
    let credential: String

    func validated() throws -> Self {
        try Self.validateURLs(urls)
        guard Self.validField(username), Self.validField(credential) else { throw TURNError.invalidCredentials }
        return self
    }

    static func validField(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func validateURLs(_ urls: [String]) throws {
        guard (1...8).contains(urls.count), Set(urls).count == urls.count,
              urls.reduce(0, { $0 + $1.utf8.count }) <= 768, urls.allSatisfy(validURL)
        else { throw TURNError.invalidServer }
    }

    // RFC 7065 URIs have no authority prefix, userinfo, fragment, or path.
    // Apply the same allowlist to user input, API results and decrypted peer data.
    static func validURL(_ value: String) -> Bool {
        guard value.utf8.count <= 320, value.utf8.allSatisfy({ (33...126).contains($0) }),
              let colon = value.firstIndex(of: ":") else { return false }
        let scheme = value[..<colon]
        guard scheme == "turn" || scheme == "turns" else { return false }
        let parts = value[value.index(after: colon)...].split(separator: "?", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 2 &&
            (parts[1] == "transport=tcp" || (scheme == "turn" && parts[1] == "transport=udp"))) else { return false }
        let server = parts[0]
        let suffix: Substring
        if server.hasPrefix("[") {
            guard let end = server.firstIndex(of: "]"),
                  IPv6Address(String(server[server.index(after: server.startIndex)..<end])) != nil,
                  !server.contains("%") else { return false }
            suffix = server[server.index(after: end)...]
        } else {
            let host = server.prefix { $0 != ":" }
            guard !host.isEmpty, host.count <= 253 else { return false }
            if host.allSatisfy({ $0.isNumber || $0 == "." }) {
                guard IPv4Address(String(host)) != nil else { return false }
            } else {
                for label in host.split(separator: ".", omittingEmptySubsequences: false) {
                    guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                          label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return false }
                }
            }
            suffix = server.dropFirst(host.count)
        }
        if suffix.isEmpty { return true }
        guard suffix.first == ":", let port = UInt16(suffix.dropFirst()), port != 0 else { return false }
        return String(port) == suffix.dropFirst()
    }

    var bridgeValue: [String: Any] {
        ["urls": urls, "username": username, "credential": credential]
    }
}

/// One more exchange, only after a verified full direct attempt has failed.
/// The request and reply travel as the entire encrypted registered payload.
/// They are never SDP, never sent to WebKit's SDP parser or logged as SDP.
enum TURNFallback: Equatable {
    case request
    case connect(TURNServer?) // nil keeps a fixed password exclusively on the host.

    static let requestBody = "JIKA-TURN/1 request"
    static let failureBody = "JIKA-TURN/1 unavailable"
    private static let hostOnly = "JIKA-TURN/1 host"
    private static let prefix = "JIKA-TURN/1 credentials "

    static func reply(for server: TURNServer?) throws -> String {
        guard let server else { return hostOnly }
        let data = try JSONEncoder().encode(server.validated())
        guard data.count <= 1440 else { throw TURNError.invalidCredentials }
        return prefix + data.base64EncodedString()
    }

    static func readReply(_ body: String) throws -> Self {
        if body == failureBody { throw TURNError.unavailable }
        if body == hostOnly { return .connect(nil) }
        guard body.hasPrefix(prefix), body.utf8.count <= 2000,
              let data = Data(base64Encoded: String(body.dropFirst(prefix.count))), data.count <= 1440,
              let server = try? JSONDecoder().decode(TURNServer.self, from: data) else { throw TURNError.negotiation }
        return try .connect(server.validated())
    }
}
