import XCTest
@testable import JIKA

final class BrowserAddressDisplayTests: XCTestCase {
    private func display(_ address: String, certificateAccepted: Bool = false,
                         file: StaticString = #filePath, line: UInt = #line) throws -> BrowserAddress.Display {
        let url = try XCTUnwrap(URL(string: address), address, file: file, line: line)
        return try XCTUnwrap(BrowserAddress.display(for: url, certificateAccepted: certificateAccepted),
                             address, file: file, line: line)
    }

    func testShowsTheHostWithoutThePathOrTheSchemesOwnPort() throws {
        let cases = [
            ("https://example.com/wiki/page?q=jika#top", "example.com"),
            ("https://example.com:443/", "example.com"),
            ("http://example.com:80/", "example.com"),
            ("https://example.com:8443/admin", "example.com:8443"),
            ("http://example.com:443/", "example.com:443"),
            ("HTTPS://WWW.Example.COM/Path", "www.example.com"),
            ("http://buildbox", "buildbox"),
            ("https://192.168.1.10:8080/", "192.168.1.10:8080")
        ]
        for (address, expected) in cases {
            XCTAssertEqual(try display(address).host, expected, address)
        }
    }

    func testLocalAddressesKeepTheirPort() throws {
        let cases = [
            ("http://localhost:3000/app", "localhost:3000"),
            ("http://localhost:80/", "localhost:80"),
            ("https://localhost:8443/", "localhost:8443"),
            ("http://127.0.0.1:4321", "127.0.0.1:4321"),
            ("http://[::1]:3000/", "[::1]:3000")
        ]
        for (address, expected) in cases {
            // A certificate never turns the Mac's own localhost into a public site.
            XCTAssertEqual(try display(address, certificateAccepted: true),
                           BrowserAddress.Display(host: expected, connection: .local), address)
        }
        let typed = try XCTUnwrap(BrowserAddress.destination(for: "localhost:3000"))
        XCTAssertEqual(BrowserAddress.display(for: typed, certificateAccepted: false),
                       BrowserAddress.Display(host: "localhost:3000", connection: .local))
    }

    func testIPv6LiteralsStayBracketed() throws {
        XCTAssertEqual(try display("https://[2001:db8::42]/").host, "[2001:db8::42]")
        XCTAssertEqual(try display("https://[2001:DB8::42]:8443/path").host, "[2001:db8::42]:8443")
        let typed = try XCTUnwrap(BrowserAddress.destination(for: "2001:db8::42"))
        XCTAssertEqual(BrowserAddress.display(for: typed, certificateAccepted: false)?.host, "[2001:db8::42]")
    }

    func testInternationalNamesAreShownEncoded() throws {
        // A decoded name could imitate another site with look-alike letters.
        XCTAssertEqual(try display("https://xn--pple-43d.com/login").host, "xn--pple-43d.com")
        let typed = try XCTUnwrap(BrowserAddress.destination(for: "例え.jp"))
        let shown = try XCTUnwrap(BrowserAddress.display(for: typed, certificateAccepted: true))
        XCTAssertEqual(shown.host, "xn--r8jz45g.jp")
        XCTAssertTrue(shown.host.allSatisfy(\.isASCII))
    }

    func testLongSubdomainChainsKeepTheEndOfTheName() throws {
        let chain = (1...40).map { "s\($0)" }.joined(separator: ".") + ".accounts.example.com"
        let shown = try display("https://\(chain)/signin?continue=https://accounts.google.com/")
        // The whole name is returned. The address bar truncates it at the head.
        XCTAssertEqual(shown.host, chain)
        let imitation = try display("https://accounts.google.com.signin.session.evil.test/accounts.google.com/")
        XCTAssertEqual(imitation.host, "accounts.google.com.signin.session.evil.test")
        XCTAssertTrue(imitation.host.hasSuffix(".evil.test"))
    }

    func testANameBeforeAnAtSignIsNeverShownAsTheHost() throws {
        let cases = [
            ("https://example.com@evil.test/", "evil.test"),
            ("https://example.com:443@evil.test:8443/example.com", "evil.test:8443"),
            ("https://accounts.example.com%2Flogin@evil.test/", "evil.test"),
            ("http://user:secret@localhost:3000/", "localhost:3000")
        ]
        for (address, expected) in cases {
            let host = try display(address).host
            XCTAssertEqual(host, expected, address)
            XCTAssertFalse(host.contains("@"), address)
            XCTAssertFalse(host.contains("example.com"), address)
        }
    }

    func testOnlyAnAcceptedCertificateIsSecure() throws {
        XCTAssertEqual(try display("https://example.com/", certificateAccepted: true).connection, .secure)
        XCTAssertEqual(try display("https://example.com/").connection, .unconfirmed)
        XCTAssertEqual(try display("http://example.com/").connection, .notSecure)
        XCTAssertEqual(try display("http://example.com/", certificateAccepted: true).connection, .notSecure)
        XCTAssertEqual(try display("http://192.168.1.10:8080/", certificateAccepted: true).connection, .notSecure)
        XCTAssertEqual(try display("https://localhost:8443/", certificateAccepted: true).connection, .local)

        let all: [BrowserAddress.Display.Connection] = [.secure, .unconfirmed, .notSecure, .local]
        XCTAssertEqual(all.filter { $0.symbol.contains("lock") }, [.secure])
        XCTAssertNil(BrowserAddress.Display.Connection.unconfirmed.label)
        XCTAssertNotNil(BrowserAddress.Display.Connection.notSecure.label)
    }

    func testOtherURLsFallBackToTheirFullText() throws {
        for address in ["file:///etc/hosts", "about:blank", "ftp://example.com/", "javascript:alert(1)", "data:text/plain,hi"] {
            let url = try XCTUnwrap(URL(string: address), address)
            XCTAssertNil(BrowserAddress.display(for: url, certificateAccepted: true), address)
        }
    }

    @MainActor
    func testARequestedAddressIsNotSecureBeforeItsPageLoads() {
        #if os(macOS)
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer })
        #else
        let model = SessionModel(role: .phone)
        #endif
        let tabs = RemoteBrowserTabs(session: model.browser)
        defer { tabs.stop() }
        let tab = tabs.selectedTab
        XCTAssertNil(tab.addressDisplay)
        tab.navigate("https://example.com/account")
        XCTAssertEqual(tab.addressURL?.absoluteString, "https://example.com/account")
        XCTAssertFalse(tab.addressCertificateAccepted)
        XCTAssertEqual(tab.addressDisplay, BrowserAddress.Display(host: "example.com", connection: .unconfirmed))
    }
}
