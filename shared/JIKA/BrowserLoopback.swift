import Darwin
import Foundation
import WebKit

struct BrowserLoopbackOrigin: Hashable {
    let host: String
    let port: UInt16
    let secure: Bool
    var scheme: String { secure ? "https" : "http" }
    var defaultPort: UInt16 { secure ? 443 : 80 }
    private var urlHost: String { host == "::1" ? "[::1]" : host }
    var authority: String { urlHost + ":" + String(port) }
    var webOrigin: String { scheme + "://" + (port == defaultPort ? urlHost : authority) }

    func replacingPort(with port: UInt16) -> BrowserLoopbackOrigin {
        BrowserLoopbackOrigin(host: host, port: port, secure: secure)
    }

    private init(host: String, port: UInt16, secure: Bool) {
        self.host = host
        self.port = port
        self.secure = secure
    }

    /// nil is a regular proxied origin. Reject alternate WebKit loopback
    /// spellings rather than accidentally resolving them on the viewer.
    init?(_ url: URL) throws {
        guard var name = url.host?.lowercased() else { throw URLError(.badURL) }
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        guard try Self.isLoopbackHost(name) else { return nil }
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let number = url.port,
              let port = UInt16(exactly: number), port != 0 else { throw URLError(.unsupportedURL) }
        self.host = name
        self.port = port
        secure = scheme == "https"
    }

    static func isLoopbackHost(_ host: String) throws -> Bool {
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        let exact = ["localhost", "127.0.0.1", "::1"].contains(name)
        if !exact {
            let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            var v4 = in_addr()
            var v6 = in6_addr()
            if bare == "localhost" || bare.hasSuffix(".localhost") ||
                (inet_aton(bare, &v4) == 1 && (v4.s_addr.bigEndian >> 24 == 127 || v4.s_addr == 0)) {
                throw URLError(.unsupportedURL)
            }
            let addr = bare.components(separatedBy: "%").first ?? bare
            if inet_pton(AF_INET6, addr, &v6) == 1 {
                let bytes = withUnsafeBytes(of: &v6) { Array($0) }
                let v4prefix = bytes.prefix(12) == Array(repeating: UInt8(0), count: 12)[...] ||
                    (bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 255 && bytes[11] == 255)
                if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] <= 1 ||
                    v4prefix && (bytes[12] == 127 || bytes.suffix(4).allSatisfy({ $0 == 0 })) {
                    throw URLError(.unsupportedURL)
                }
            }
            return false
        }
        return true
    }
}

@MainActor
final class BrowserLoopbackGrant {
    let origin: BrowserLoopbackOrigin
    static let cookiePrefix = "__JIKALoopback_"
    private let name = cookiePrefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private let token = UUID().uuidString + UUID().uuidString
    private var store: WKHTTPCookieStore?
    private var cookie: HTTPCookie?
    private var retired = false
    private var tickets: [UUID: BrowserPortTicket] = [:]

    func hasTicket(_ id: UUID) -> Bool { tickets[id] != nil }

    func register(_ ticket: BrowserPortTicket) {
        tickets = tickets.filter { $0.value.expires > .now }
        guard !retired, tickets.count < 1024, tickets[ticket.id] == nil else { return }
        tickets[ticket.id] = ticket
    }

    func revokeTickets(for holder: UUID) {
        tickets = tickets.filter { $0.value.holder != holder }
    }

    init(origin: BrowserLoopbackOrigin) {
        self.origin = origin
    }

    func installCookie(in store: WKHTTPCookieStore) async throws {
        let url = URL(string: origin.webOrigin + "/")!
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: [
            "Set-Cookie": "\(name)=\(token); Path=/; HttpOnly; SameSite=Lax" + (origin.secure ? "; Secure" : "")
        ], for: url)
        guard let cookie = cookies.first, cookie.isHTTPOnly else { throw URLError(.cannotCreateFile) }
        self.store = store
        self.cookie = cookie
        await restoreCookie()
        if retired { throw CancellationError() }
    }

    func restoreCookie() async {
        guard !retired, let store, let cookie else { return }
        await store.setCookie(cookie)
        if retired { await store.deleteCookie(cookie) }
    }

    func retire() {
        retired = true
        if let cookie, let store { Task { await store.deleteCookie(cookie) } }
    }

    func authenticatedRequest(_ header: Data, reader: BrowserHTTPReader) -> BrowserForwardedRequest? {
        guard !retired else { return nil }
        if let route = BrowserPortTicket.route(in: header) {
            // An expired or revoked ticket must never reach the peer, even with cookies.
            guard var ticket = tickets[route.id], ticket.expires > .now, ticket.path == route.path,
                  let request = try? BrowserForwardedRequest(header, reader: reader, origin: origin, cookieName: name,
                                                             token: token, ticket: ticket) else { return nil }
            if request.isPreflight {
                guard !ticket.usedPreflight else { return nil }
                ticket.usedPreflight = true
                tickets[route.id] = ticket
            } else {
                tickets.removeValue(forKey: route.id)
            }
            return request
        }
        return try? BrowserForwardedRequest(header, reader: reader, origin: origin, cookieName: name, token: token)
    }
}

@MainActor
final class BrowserHTTPReader {
    var pending = Data()

    func through(_ delimiter: Data, maximum: Int, from socket: BrowserSocket) async throws -> Data {
        while true {
            if let end = pending.range(of: delimiter)?.upperBound {
                guard end <= maximum else { throw URLError(.dataLengthExceedsMaximum) }
                let result = pending.prefix(end)
                pending = Data(pending.dropFirst(end))
                return Data(result)
            }
            guard pending.count < maximum, let data = try await socket.read() else { throw URLError(.badServerResponse) }
            pending.append(data)
        }
    }

    func forward(_ count: Int, from socket: BrowserSocket, to stream: BrowserTunnelStream) async throws {
        var count = count
        while count > 0 {
            if pending.isEmpty {
                guard let bytes = try await socket.read(maximum: min(count, BrowserSocket.chunk)) else {
                    throw URLError(.networkConnectionLost)
                }
                pending = bytes
            }
            let size = min(count, pending.count)
            let part = Data(pending.prefix(size))
            pending = Data(pending.dropFirst(size))
            try await stream.write(part)
            count -= size
        }
    }
}

@MainActor
struct BrowserForwardedRequest {
    enum Body { case length(Int), chunked, webSocket }
    let headers: Data
    private(set) var isPreflight = false
    private let body: Body
    private let reader: BrowserHTTPReader
    var isWebSocket: Bool { if case .webSocket = body { return true }; return false }

    init(_ header: Data, reader: BrowserHTTPReader, origin: BrowserLoopbackOrigin, cookieName: String, token: String,
         ticket: BrowserPortTicket? = nil) throws {
        self.reader = reader
        guard let raw = String(data: header, encoding: .isoLatin1), raw.hasSuffix("\r\n\r\n") else { throw URLError(.badURL) }
        let lines = raw.components(separatedBy: "\r\n").dropLast(2)
        guard let line = lines.first else { throw URLError(.badURL) }
        let words = line.split(separator: " ")
        guard words.count == 3, words[0] != "CONNECT", words[1].hasPrefix("/"),
              words[2] == "HTTP/1.1" || words[2] == "HTTP/1.0" else { throw URLError(.badURL) }
        var requestLine = line
        var sourceOrigins: [String] = [], preflightMethods: [String] = []
        if let ticket {
            requestLine = String(words[0]) + " " + ticket.path + " " + String(words[2])
        }
        var result = [requestLine], hosts: [String] = [], lengths: [String] = [], transfers: [String] = []
        var authenticated = false, webSocket = false, upgrade = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { throw URLError(.badURL) }
            let key = line[..<colon].lowercased()
            guard key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || "!#$%&'*+-.^_`|~".utf8.contains($0) }),
                  !line.utf8.contains(where: { $0 < 32 && $0 != 9 || $0 == 127 }) else { throw URLError(.badURL) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "cookie":
                let fields = value.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                if fields.contains(cookieName + "=" + token) { authenticated = true }
                let remaining = fields.filter { !$0.hasPrefix(BrowserLoopbackGrant.cookiePrefix) && !$0.isEmpty }
                if !remaining.isEmpty { result.append("Cookie: " + remaining.joined(separator: "; ")) }
            case "proxy-authorization", "proxy-connection": break
            case "connection":
                upgrade = value.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }
            default:
                if key == "origin" { sourceOrigins.append(value) }
                if key == "access-control-request-method" { preflightMethods.append(value) }
                if key == "host" { hosts.append(value.lowercased()) }
                if key == "content-length" { lengths.append(value) }
                if key == "transfer-encoding" { transfers.append(value.lowercased()) }
                if key == "upgrade" { webSocket = value.lowercased() == "websocket" }
                result.append(line)
            }
        }
        if let ticket {
            let originMatches = sourceOrigins.isEmpty || sourceOrigins == [ticket.source]
            let methodMatches = String(words[0]) == ticket.method && preflightMethods.isEmpty
            isPreflight = words[0] == "OPTIONS" && preflightMethods == [ticket.method] && sourceOrigins == [ticket.source]
            guard originMatches && (methodMatches || isPreflight) else { throw URLError(.userAuthenticationRequired) }
            authenticated = true
        }
        let defaultHost = origin.host == "::1" ? "[::1]" : origin.host
        guard authenticated, hosts == [origin.authority] || (origin.port == origin.defaultPort && hosts == [defaultHost]) else {
            throw URLError(.userAuthenticationRequired)
        }
        if webSocket && upgrade && lengths.isEmpty && transfers.isEmpty {
            result.append("Connection: Upgrade")
            body = .webSocket
        } else {
            result.append("Connection: close")
            if transfers == ["chunked"], lengths.isEmpty { body = .chunked }
            else if transfers.isEmpty, lengths.isEmpty { body = .length(0) }
            else if transfers.isEmpty, lengths.count == 1, let length = Int(lengths[0]), length >= 0,
                    lengths[0].utf8.allSatisfy({ (48...57).contains($0) }) { body = .length(length) }
            else { throw URLError(.badURL) }
        }
        guard let encoded = (result.joined(separator: "\r\n") + "\r\n\r\n").data(using: .isoLatin1) else {
            throw URLError(.badURL)
        }
        headers = encoded
    }

    func sendBody(from socket: BrowserSocket, to stream: BrowserTunnelStream) async throws {
        switch body {
        case .length(let count): try await reader.forward(count, from: socket, to: stream)
        case .webSocket:
            try await reader.forward(reader.pending.count, from: socket, to: stream)
            while let data = try await socket.read() { try await stream.write(data) }
        case .chunked:
            let crlf = Data("\r\n".utf8)
            while true {
                let line = try await reader.through(crlf, maximum: 1024, from: socket)
                let raw = line.dropLast(2).prefix { $0 != 59 }
                guard !raw.isEmpty, raw.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      let digits = String(data: raw, encoding: .ascii), let size = Int(digits, radix: 16) else { throw URLError(.badURL) }
                try await stream.write(line)
                if size == 0 {
                    var trailerBytes = 0
                    while true {
                        let trailer = try await reader.through(crlf, maximum: 8192, from: socket)
                        trailerBytes += trailer.count
                        guard trailerBytes <= 8192 else { throw URLError(.dataLengthExceedsMaximum) }
                        if trailer == crlf { try await stream.write(crlf); return }
                        // Trailers have no effect on the local authentication or framing.
                        guard !trailer.starts(with: [32]), !trailer.starts(with: [9]) else { throw URLError(.badURL) }
                    }
                }
                try await reader.forward(size, from: socket, to: stream)
                let terminator = try await reader.through(crlf, maximum: 2, from: socket)
                try await stream.write(terminator)
            }
        }
    }
}
