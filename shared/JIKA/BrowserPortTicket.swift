import Foundation

/// A credentialless cross-origin fetch and its CORS preflight share a URL. Bind
/// a single-use ticket to that exact request without adding a CORS request header.
struct BrowserPortTicket {
    static let queryKey = "__jika_port_request"
    let id: UUID
    let holder: UUID
    let source: String
    let path: String
    let method: String
    let expires = ContinuousClock.now + .seconds(30)
    var usedPreflight = false

    static func route(in header: Data) -> (id: UUID, path: String)? {
        guard let end = header.range(of: Data([13, 10]))?.lowerBound,
              let line = String(data: header[..<end], encoding: .isoLatin1) else { return nil }
        let words = line.split(separator: " ")
        guard words.count == 3, let index = words[1].lastIndex(where: { $0 == "?" || $0 == "&" }) else { return nil }
        let field = words[1].suffix(from: words[1].index(after: index))
        let prefix = queryKey + "="
        guard field.hasPrefix(prefix), let id = UUID(uuidString: String(field.dropFirst(prefix.count))) else { return nil }
        return (id, String(words[1][..<index]))
    }
}
