import Foundation
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class BrowserLoopbackTests: XCTestCase {
    func testLoopbackOriginsHaveAnExplicitHTTPPortAndCanonicalHost() throws {
        for host in ["localhost", "127.0.0.1", "[::1]"] {
            let origin = try XCTUnwrap(BrowserLoopbackOrigin(URL(string: "http://" + host + ":4321/a")!))
            XCTAssertEqual(origin.authority, host + ":4321")
        }
        let regular = try BrowserLoopbackOrigin(URL(string: "https://example.invalid")!)
        XCTAssertNil(regular)
        XCTAssertEqual(try BrowserLoopbackOrigin(URL(string: "https://localhost:2345/")!)?.webOrigin, "https://localhost:2345")
        for url in ["https://localhost", "http://localhost", "http://localhost:0", "http://localhost:65536",
                    "http://127.1:123", "http://127.0.0.2:123", "http://2130706433:123",
                    "http://localhost.:80", "http://a.localhost:80", "http://0.0.0.0:80",
                    "http://[::]:80", "http://[::ffff:127.0.0.1]:80", "http://[0:0:0:0:0:0:0:1]:80"] {
            try XCTAssertThrowsError(BrowserLoopbackOrigin(XCTUnwrap(URL(string: url))), url)
        }
    }

    func testLocalAddressWithoutAPortExplainsWhatToEnter() throws {
        let unsupported = URLError(.unsupportedURL)
        func message(_ error: Error, _ address: String) throws -> String {
            try RemoteBrowserTab.errorMessage(for: error, destination: XCTUnwrap(URL(string: address)))
        }
        for address in ["http://localhost", "https://localhost/path", "http://127.0.0.1", "http://[::1]/", "http://localhost:0"] {
            XCTAssertEqual(try message(unsupported, address), L("browser.localhost.port.hint"), address)
        }
        for address in ["https://localhost:2345", "http://a.localhost", "http://127.0.0.2", "https://example.com"] {
            XCTAssertEqual(try message(unsupported, address), unsupported.localizedDescription, address)
        }
        let refused = URLError(.cannotConnectToHost)
        XCTAssertEqual(try message(refused, "http://localhost"), refused.localizedDescription)
        XCTAssertNotEqual(L("browser.localhost.port.hint"), unsupported.localizedDescription)
    }

    func testLoopbackCredentialsAndRequestFraming() throws {
        let origin = try XCTUnwrap(BrowserLoopbackOrigin(URL(string: "http://localhost:3210")!))
        let name = BrowserLoopbackGrant.cookiePrefix + "test"
        func request(_ fields: [String]) throws -> BrowserForwardedRequest {
            let lines = ["POST /test HTTP/1.1"] + fields
            return try BrowserForwardedRequest(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8),
                                               reader: BrowserHTTPReader(), origin: origin,
                                               cookieName: name, token: "testcredential")
        }
        let auth = "Cookie: a=1; " + name + "=testcredential; " + BrowserLoopbackGrant.cookiePrefix + "previous=old; b=2"
        let valid = ["Host: localhost:3210", auth]
        let forwarded = try request(valid + ["Content-Length: 12000", "Connection: keep-alive", "Authorization: Bearer own"])
        let headers = String(decoding: forwarded.headers, as: UTF8.self)
        XCTAssertTrue(headers.contains("Cookie: a=1; b=2\r\n"))
        XCTAssertTrue(headers.contains("Content-Length: 12000\r\n"))
        XCTAssertTrue(headers.contains("Connection: close\r\n"))
        XCTAssertTrue(headers.contains("Authorization: Bearer own\r\n"))
        XCTAssertFalse(headers.contains(BrowserLoopbackGrant.cookiePrefix))
        XCTAssertFalse(forwarded.isWebSocket)
        XCTAssertTrue(try request(valid + ["Upgrade: websocket", "Connection: keep-alive, Upgrade"]).isWebSocket)
        XCTAssertNoThrow(try request(valid + ["Transfer-Encoding: chunked"]))
        for fields in [["Host: localhost:3210"], ["Host: localhost:3211", auth],
                       ["Host: 127.0.0.1:3210", auth], ["Host: localhost:3210", "Cookie: \(name)=wrong"],
                       valid + ["Host: other"], valid + ["Content-Length: 1", "Transfer-Encoding: chunked"],
                       valid + ["Content-Length: 5", "Content-Length: 5"], valid + ["Content-Length: +5"],
                       valid + ["Transfer-Encoding: gzip"], valid + [" X-Test: hidden"]] {
            XCTAssertThrowsError(try request(fields))
        }
    }

    func testPortTicketIsBoundToOneRequestAndItsPreflight() throws {
        let origin = try XCTUnwrap(BrowserLoopbackOrigin(URL(string: "http://[::1]:80")!))
        let source = origin.replacingPort(with: 3000)
        XCTAssertEqual(origin.webOrigin, "http://[::1]")
        XCTAssertEqual(source.webOrigin, "http://[::1]:3000")
        let destination = RemoteBrowserTab.restoringLocalPort(in: URL(string: "http://[::1]/api")!)
        XCTAssertEqual(try BrowserLoopbackOrigin(destination), origin)
        let grant = BrowserLoopbackGrant(origin: origin)
        let ticket = BrowserPortTicket(id: UUID(), holder: UUID(), source: source.webOrigin,
                                       path: "/api?one=1%202", method: "POST")
        func authorize(_ method: String, path: String? = nil,
                       sourceOrigin: String? = nil, preflight: String? = nil) -> BrowserForwardedRequest? {
            let tagged = (path ?? ticket.path) + "&" + BrowserPortTicket.queryKey + "=" + ticket.id.uuidString
            var lines = [method + " " + tagged + " HTTP/1.1", "Host: [::1]", "Origin: " + (sourceOrigin ?? source.webOrigin)]
            if let preflight { lines.append("Access-Control-Request-Method: " + preflight) }
            return grant.authenticatedRequest(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8),
                                              reader: BrowserHTTPReader())
        }
        grant.register(ticket)
        XCTAssertNil(authorize("GET"))
        XCTAssertNil(authorize("POST", path: "/elsewhere?q=1"))
        XCTAssertNil(authorize("POST", sourceOrigin: "http://other.invalid"))
        XCTAssertNil(authorize("OPTIONS", preflight: "DELETE"))
        XCTAssertNotNil(authorize("OPTIONS", preflight: "POST"))
        XCTAssertNil(authorize("OPTIONS", preflight: "POST"))
        let accepted = try XCTUnwrap(authorize("POST"))
        XCTAssertTrue(String(decoding: accepted.headers, as: UTF8.self).hasPrefix("POST /api?one=1%202 HTTP/1.1\r\n"))
        XCTAssertNil(authorize("POST"))
        grant.register(ticket)
        grant.revokeTickets(for: ticket.holder)
        XCTAssertNil(authorize("POST"))
    }

    func testCredentialInstalledHttpOnlyThenRemovedOnRetirement() async throws {
        let dataStore = WKWebsiteDataStore.nonPersistent()
        defer { withExtendedLifetime(dataStore) {} }
        let store = dataStore.httpCookieStore
        let origin = try XCTUnwrap(BrowserLoopbackOrigin(URL(string: "http://localhost:3210")!))
        let grant = BrowserLoopbackGrant(origin: origin)
        try await grant.installCookie(in: store)
        let cookies = await store.allCookies()
        let cookie = try XCTUnwrap(cookies.first { $0.name.hasPrefix(BrowserLoopbackGrant.cookiePrefix) })
        XCTAssertEqual(cookie.domain, "localhost")
        XCTAssertTrue(cookie.isHTTPOnly)
        grant.retire()
        let deadline = ContinuousClock.now + .seconds(5)
        while await store.allCookies().contains(where: { $0.name == cookie.name }) {
            guard ContinuousClock.now < deadline else { return XCTFail("Retired cookie remained in WebKit store") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
