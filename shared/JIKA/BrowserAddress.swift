import Foundation
import Network

enum BrowserAddress {
    static func destination(for input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let scheme = text.prefix { $0 != ":" }.lowercased()
        if text.contains(":"), ["http", "https"].contains(scheme) {
            guard let url = URL(string: text), isWebURL(url) else { return nil }
            return url
        }
        // Keep unsupported URLs (which can contain private data) out of search queries.
        if text.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) != nil ||
            text.contains(":") && ["about", "blob", "data", "file", "javascript", "mailto", "tel"].contains(scheme) {
            return nil
        }

        let address = IPv6Address(text) == nil ? text : "[\(text)]"
        if var parts = URLComponents(string: "https://" + address) {
            guard parts.password == nil else { return nil }
            let authority = address.prefix { !"/?#".contains($0) }
            if !authority.contains(where: \.isWhitespace), parts.user == nil,
               let host = parts.url?.host?.lowercased(), looksLikeHost(host, port: parts.port) {
                if ["localhost", "127.0.0.1", "::1"].contains(host) { parts.scheme = "http" }
                return parts.url
            }
        }

        var search = URLComponents()
        search.scheme = "https"
        search.host = "www.google.com"
        search.path = "/search"
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        // Google decodes a literal plus as a space in form-style query parameters.
        search.percentEncodedQuery = search.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return search.url
    }

    static func isWebURL(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased()) && url.host?.isEmpty == false &&
            url.user == nil && url.password == nil
    }

    private static func looksLikeHost(_ host: String, port: Int?) -> Bool {
        if host == "localhost" || IPv6Address(host) != nil { return true }
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1 || port != nil else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.first != "-" && label.last != "-" && label.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
            }
        }
    }
}
