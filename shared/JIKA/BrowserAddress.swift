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

    /// The address while it is not being edited. Only the host is shown, so a long path
    /// or a name placed before an "@" can never stand where the site's name is read.
    struct Display: Equatable {
        enum Connection: Equatable {
            /// HTTPS, and WebKit accepted the certificate of the page being shown.
            case secure
            /// HTTPS that is still loading, did not load, or showed insecure content.
            case unconfirmed
            case notSecure
            /// A service on the connected Mac itself.
            case local
        }

        /// Truncate this at its head: the end of the name is the part that identifies the site.
        let host: String
        let connection: Connection
    }

    static func display(for url: URL, certificateAccepted: Bool) -> Display? {
        // WebKit can report a URL whose path or query URLComponents does not accept.
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        guard let scheme = (parts?.scheme ?? url.scheme)?.lowercased(), ["http", "https"].contains(scheme),
              var name = (parts?.encodedHost ?? url.host)?.lowercased() else { return nil }
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        // The encoded form of an international name is ASCII. Showing it decoded would need a
        // policy for look-alike characters. A name WebKit cannot load falls back to the full URL.
        guard !name.isEmpty, name.utf8.allSatisfy({
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 || $0 == 58
        }) else { return nil }
        let local = ["localhost", "127.0.0.1", "::1"].contains(name)
        var host = name.contains(":") ? "[\(name)]" : name
        // A local port names the service. Elsewhere the scheme's own port adds nothing.
        if let port = parts?.port ?? url.port, local || port != (scheme == "https" ? 443 : 80) { host += ":\(port)" }
        let connection: Display.Connection
        if local {
            connection = .local
        } else if scheme == "http" {
            connection = .notSecure
        } else {
            connection = certificateAccepted ? .secure : .unconfirmed
        }
        return Display(host: host, connection: connection)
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
