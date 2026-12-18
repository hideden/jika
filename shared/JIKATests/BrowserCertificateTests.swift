import Foundation
import Security
import XCTest
@testable import JIKA

final class BrowserCertificateTests: XCTestCase {
    // Only the leaf is supplied. The issuer has an organization but no common name.
    static func untrustedPeerError() throws -> NSError {
        let encoded = """
            MIIBdTCCARqgAwIBAgIBBzAKBggqhkjOPQQDAjAoMQswCQYDVQQGEwJVUzEZMBcGA1UECgwQSklL
            QSBUZXN0IElzc3VlcjAeFw0yNjEyMDQxNDA4MjZaFw0yNjEyMDUxNDA4MjZaMBsxGTAXBgNVBAMM
            EGNlcnRpZmljYXRlLnRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAARP4d5DTuGFoV+8lGlC
            WpgKMAgQmEzoV87WWau/Qhb//DKJZvEq5UxlrGav0TMgDZwIG755k5wUB55OEEw3UDEqo0IwQDAd
            BgNVHQ4EFgQU4hEBcBZf24KNrBuGWCOGgPDbrFIwHwYDVR0jBBgwFoAU4Sa9Ul5QeMBatqj5nFHO
            NjCHyDkwCgYIKoZIzj0EAwIDSQAwRgIhAOLSiX3M3qIIR2qCZ/tJYaEEzu+EY0By0MNwDhIk7a//
            AiEA26Az/Y5DXoi6kY52slrpo90myDDZ1fRyevZ6Ok+NkO0=
            """
        let der = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        let leaf = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(leaf, SecPolicyCreateSSL(true, "certificate.test" as CFString), &trust),
                       errSecSuccess)
        let peer = try XCTUnwrap(trust)
        SecTrustSetNetworkFetchAllowed(peer, false)
        return NSError(domain: NSURLErrorDomain, code: URLError.serverCertificateUntrusted.rawValue, userInfo: [
            NSURLErrorFailingURLErrorKey: URL(string: "https://certificate.test/")!,
            NSURLErrorFailingURLPeerTrustErrorKey: peer
        ])
    }

    func testFailureShowsTheOriginalLeafWhenTheIssuerCertificateIsMissing() throws {
        let error = try Self.untrustedPeerError()
        let certificate = try XCTUnwrap(BrowserCertificate(error: error))
        XCTAssertEqual(certificate.host, "certificate.test")
        XCTAssertEqual(certificate.subject, "certificate.test")
        XCTAssertEqual(certificate.issuer, "C=US, O=JIKA Test Issuer")
        // Independent openssl x509 -sha256 -fingerprint of the fixture.
        XCTAssertEqual(certificate.fingerprint, "E4:3B:6D:1C:7E:28:7D:DE:19:B9:29:78:6B:70:8D:E2:60:FC:C8:15:53:D4:59:DF:58:2A:3A:87:46:3C:23:C5")
        let wrapper = NSError(domain: "WebKitErrorDomain", code: 0, userInfo: [NSUnderlyingErrorKey: error])
        XCTAssertEqual(BrowserCertificate(error: wrapper), certificate)
    }

    func testUnrelatedFailureOrMissingPeerTrustHasNoCertificate() throws {
        let error = try Self.untrustedPeerError()
        XCTAssertNil(BrowserCertificate(error: NSError(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue,
                                                        userInfo: error.userInfo)))
        XCTAssertNil(BrowserCertificate(error: URLError(.serverCertificateUntrusted) as NSError))
    }
}

@MainActor
final class BrowserAuthorityTests: XCTestCase {
    // Public test certificates only. The leaf is signed by this private test CA.
    static let root = """
        -----BEGIN CERTIFICATE-----
        MIIBdTCCARygAwIBAgIUbrYEyWB+aypPq4dFJZV2DzwfBlswCgYIKoZIzj0EAwIw
        GTEXMBUGA1UEAwwOSklLQSBUZXN0IFJvb3QwHhcNMjYxMjE4MDM0ODQyWhcNNDYx
        MjEzMDM0ODQyWjAZMRcwFQYDVQQDDA5KSUtBIFRlc3QgUm9vdDBZMBMGByqGSM49
        AgEGCCqGSM49AwEHA0IABInRczS31D6bpdFw5P6xyKKKYyAag+y+qOFGZqxanpip
        4qxxlam9H7ygAW1bcR5WRVma1HzJn8gv5BM74NeKuyKjQjBAMB0GA1UdDgQWBBSC
        arPQaVZt5aeGxOeGKJcvGcm4rjAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQE
        AwIBBjAKBggqhkjOPQQDAgNHADBEAiAEGvBcJH/OaiWBjYqELUyJN5RuUIyt+84g
        WbmhYvRjAwIgL/sfBvW5vQLxM+O/GgFKKzJQsvdJRQcWNEavPXTJKnk=
        -----END CERTIFICATE-----
        """
    private let leaf = """
        MIIBbTCCAROgAwIBAgIUIgKm8gXzUbUhwl0ikr1+tUantxswCgYIKoZIzj0EAwIw
        GTEXMBUGA1UEAwwOSklLQSBUZXN0IFJvb3QwHhcNMjYxMjE4MDM1MDAzWhcNMjcw
        MzE4MDM1MDAzWjAXMRUwEwYDVQQDDAxicm93c2VyLnRlc3QwWTATBgcqhkjOPQIB
        BggqhkjOPQMBBwNCAAQSSBHTkytTN28QjgMfDHf77vUW+jPrVTx7ri9mxGXLbUiL
        2ew9e3qconR26TUmwINDH48a+V91QjXpTvEMUjAIozswOTAXBgNVHREEEDAOggxi
        cm93c2VyLnRlc3QwEwYDVR0lBAwwCgYIKwYBBQUHAwEwCQYDVR0TBAIwADAKBggq
        hkjOPQQDAgNIADBFAiEAvxxiRIvuzZPcrRlpXpJcTOZqzi1H+HJZho1wFcxM0ZoC
        ID6xJJFbSeAGJ9Jwuuj2YuFRBvS3tKubbqbEE3OO+JFD
        """

    private let missingEKU = """
        MIIBWDCB/qADAgECAhQam9M63IKcIcGYyqA/vZCAeY9sGDAKBggqhkjOPQQDAjAZ
        MRcwFQYDVQQDDA5KSUtBIFRlc3QgUm9vdDAeFw0yNjEyMTgwNDI1MDBaFw0yNzAz
        MTgwNDI1MDBaMBcxFTATBgNVBAMMDGJyb3dzZXIudGVzdDBZMBMGByqGSM49AgEG
        CCqGSM49AwEHA0IABBJIEdOTK1M3bxCOAx8Md/vu9Rb6M+tVPHuuL2bEZcttSIvZ
        7D17epyidHbpNSbAg0Mfjxr5X3VCNelO8QxSMAijJjAkMBcGA1UdEQQQMA6CDGJy
        b3dzZXIudGVzdDAJBgNVHRMEAjAAMAoGCCqGSM49BAMCA0kAMEYCIQDRzrciLUi7
        20CoPIlTxS/ZuV/xn4lX9exLi35H3grstQIhAMsgyz21VwQRMQnnGz2DtKUPG2mN
        4uFcuTrEQi6BWMR1
        """
    private let clientOnlyEKU = """
        MIIBbDCCAROgAwIBAgIUX7t2/RGY7BpxW24daRbzL3Cv2WAwCgYIKoZIzj0EAwIw
        GTEXMBUGA1UEAwwOSklLQSBUZXN0IFJvb3QwHhcNMjYxMjE4MDQyNTAwWhcNMjcw
        MzE4MDQyNTAwWjAXMRUwEwYDVQQDDAxicm93c2VyLnRlc3QwWTATBgcqhkjOPQIB
        BggqhkjOPQMBBwNCAAQSSBHTkytTN28QjgMfDHf77vUW+jPrVTx7ri9mxGXLbUiL
        2ew9e3qconR26TUmwINDH48a+V91QjXpTvEMUjAIozswOTAXBgNVHREEEDAOggxi
        cm93c2VyLnRlc3QwCQYDVR0TBAIwADATBgNVHSUEDDAKBggrBgEFBQcDAjAKBggq
        hkjOPQQDAgNHADBEAiBeDFgR6WIDpZK/Gbg7L30G9PU9NuwhU8gFn6WeMZjb7AIg
        ftxH/5x7yz36KgigMXTLT2+35pv8lHzZGqTObng6620=
        """
    private let anyEKU = """
        MIIBaTCCAQ+gAwIBAgIUYVYH9vQ0bGkw2XDdOn3c9/KQ38AwCgYIKoZIzj0EAwIw
        GTEXMBUGA1UEAwwOSklLQSBUZXN0IFJvb3QwHhcNMjYxMjE4MDQyNTAwWhcNMjcw
        MzE4MDQyNTAwWjAXMRUwEwYDVQQDDAxicm93c2VyLnRlc3QwWTATBgcqhkjOPQIB
        BggqhkjOPQMBBwNCAAQSSBHTkytTN28QjgMfDHf77vUW+jPrVTx7ri9mxGXLbUiL
        2ew9e3qconR26TUmwINDH48a+V91QjXpTvEMUjAIozcwNTAXBgNVHREEEDAOggxi
        cm93c2VyLnRlc3QwCQYDVR0TBAIwADAPBgNVHSUECDAGBgRVHSUAMAoGCCqGSM49
        BAMCA0gAMEUCIQCxqFxZAPj6c9wbwNR53KSAfX0DG9UZJuF+X50ieWZdtAIgelGt
        ohcZepNxCf3BwbWH0+fJ02MVaCYJKGr0K51Qwq4=
        """

    func testOnlyAbsentLeafEKUForEnabledRootCanBeExcepted() async throws {
        let suite = "BrowserAuthorityTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try XCTUnwrap(BrowserAuthority(Data(Self.root.utf8)))
        let client = BrowserAuthorities(registration: UUID(), defaults: defaults, isCurrent: { true })
        client.update([root])
        let host = "browser.test"
        func makeTrust(_ encoded: String) throws -> SecTrust {
            let bytes = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
            let leaf = try XCTUnwrap(SecCertificateCreateWithData(nil, bytes as CFData))
            var result: SecTrust?
            XCTAssertEqual(SecTrustCreateWithCertificates(leaf, SecPolicyCreateSSL(true, host as CFString), &result), errSecSuccess)
            let trust = try XCTUnwrap(result)
            SecTrustSetNetworkFetchAllowed(trust, false)
            SecTrustSetVerifyDate(trust, Date(timeIntervalSince1970: 1798761600) as CFDate)
            return trust
        }
        let original = try makeTrust(missingEKU)
        let disabled = await client.validatedTrust(original, host: host)
        XCTAssertNil(disabled)
        client.setEnabled(true, id: root.id)
        let accepted = await client.validatedTrust(original, host: host)
        XCTAssertTrue(SecTrustEvaluateWithError(try XCTUnwrap(accepted), nil))
        XCTAssertFalse(SecTrustEvaluateWithError(original, nil))
        let mismatch = await client.validatedTrust(original, host: "wrong.test")
        XCTAssertNil(mismatch)
        var tampered = try XCTUnwrap(Data(base64Encoded: missingEKU, options: .ignoreUnknownCharacters))
        tampered[tampered.count - 1] ^= 1
        let badSignature = await client.validatedTrust(try makeTrust(tampered.base64EncodedString()), host: host)
        XCTAssertNil(badSignature)
        for encoded in [clientOnlyEKU, anyEKU] {
            let denied = await client.validatedTrust(try makeTrust(encoded), host: host)
            XCTAssertNil(denied)
        }
        SecTrustSetVerifyDate(original, Date(timeIntervalSince1970: 1830297600) as CFDate)
        let expired = await client.validatedTrust(original, host: host)
        XCTAssertNil(expired)
        client.setEnabled(false, id: root.id)
        let revoked = await client.validatedTrust(try makeTrust(missingEKU), host: host)
        XCTAssertNil(revoked)
    }

    func testImportAcceptsOneRootOnly() throws {
        let ca = try XCTUnwrap(BrowserAuthority(Data(Self.root.utf8)))
        XCTAssertEqual(ca.name, "JIKA Test Root")
        XCTAssertEqual(BrowserAuthority(ca.der)?.id, ca.id)
        XCTAssertNil(BrowserAuthority(Data(leaf.utf8)))
        XCTAssertNil(BrowserAuthority(Data((Self.root + "\n" + Self.root).utf8)))
        XCTAssertNil(BrowserAuthority(Data("invalid".utf8)))
        XCTAssertNil(BrowserAuthority(ca.der + ca.der))
        XCTAssertNil(BrowserAuthority(Data(repeating: 1, count: BrowserAuthority.maximumBytes + 1)))
    }

    func testRegistrationScopeAndTrust() async throws {
        let suite = "BrowserAuthorityTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registration = UUID()
        let ca = try XCTUnwrap(BrowserAuthority(Data(Self.root.utf8)))
        func store(_ id: UUID) -> BrowserAuthorities {
            let client = BrowserAuthorities(registration: id, defaults: defaults, isCurrent: { true })
            client.update(BrowserAuthority.offered([ca.der, ca.der]))
            return client
        }
        let host = "browser.test"
        let data = try XCTUnwrap(Data(base64Encoded: leaf, options: .ignoreUnknownCharacters))
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
        var result: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(cert, SecPolicyCreateSSL(true, host as CFString), &result), errSecSuccess)
        let trust = try XCTUnwrap(result)
        SecTrustSetNetworkFetchAllowed(trust, false)
        // Within the 90-day fixture lifetime.
        SecTrustSetVerifyDate(trust, Date(timeIntervalSince1970: 1798761600) as CFDate)
        XCTAssertFalse(SecTrustEvaluateWithError(trust, nil))
        let first = store(registration)
        XCTAssertEqual(first.items.first?.enabled, false)
        let initial = await first.validatedTrust(trust, host: host)
        XCTAssertNil(initial)
        first.setEnabled(true, id: ca.id)
        XCTAssertEqual(first.items.count, 1)
        let second = store(UUID())
        let other = await second.validatedTrust(trust, host: host)
        XCTAssertNil(other)
        let restored = store(registration)
        XCTAssertEqual(restored.items.first?.enabled, true)
        let accepted = await restored.validatedTrust(trust, host: host)
        XCTAssertNotNil(accepted)
        XCTAssertFalse(SecTrustEvaluateWithError(trust, nil))
        let wrongHost = await restored.validatedTrust(trust, host: "wrong.test")
        XCTAssertNil(wrongHost)
        SecTrustSetVerifyDate(trust, Date(timeIntervalSince1970: 1830297600) as CFDate)
        let expired = await restored.validatedTrust(trust, host: host)
        XCTAssertNil(expired)
        SecTrustSetVerifyDate(trust, Date(timeIntervalSince1970: 1798761600) as CFDate)
        var changes = 0
        restored.onTrustChange = { _ in changes += 1 }
        restored.setEnabled(false, id: ca.id)
        let disabled = await store(registration).validatedTrust(trust, host: host)
        XCTAssertNil(disabled)
        restored.setEnabled(true, id: ca.id)
        restored.update([])
        XCTAssertEqual(changes, 3)
        XCTAssertTrue(restored.items.isEmpty)
        XCTAssertEqual(store(registration).items.first?.enabled, false)
        restored.update([ca])
        restored.setEnabled(true, id: ca.id)
        BrowserAuthorities.forget(registration, defaults: defaults)
        XCTAssertEqual(store(registration).items.first?.enabled, false)
    }

    func testDistributionIsCompatibleWithLegacyPermissionFrames() throws {
        enum Legacy: Codable { case permission(grant: UUID?, secureLoopback: Bool?) }
        let ca = try XCTUnwrap(BrowserAuthority(Data(Self.root.utf8)))
        let id = UUID()
        let frame = BrowserTunnelFrame.permission(grant: id, secureLoopback: true, authorities: [ca.der])
        let bytes = try JSONEncoder().encode(frame)
        guard case let .permission(token, secure) = try JSONDecoder().decode(Legacy.self, from: bytes) else { return XCTFail() }
        XCTAssertEqual(token, id)
        XCTAssertEqual(secure, true)
        let old = try JSONEncoder().encode(Legacy.permission(grant: id, secureLoopback: true))
        guard case let .permission(_, _, roots) = try JSONDecoder().decode(BrowserTunnelFrame.self, from: old) else { return XCTFail() }
        XCTAssertNil(roots)
        XCTAssertTrue(BrowserAuthority.offered([Data(Self.root.utf8)]).isEmpty)
        XCTAssertTrue(BrowserAuthority.offered(Array(repeating: ca.der, count: 17)).isEmpty)
        XCTAssertTrue(BrowserAuthority.offered([ca.der, Data(count: BrowserAuthority.distributionLimit)]).isEmpty)
    }

    #if os(macOS)
    func testHostPersistsOnlySelectedPublicRoots() throws {
        let suite = "MacBrowserAuthorities.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = MacBrowserAuthorities(defaults: defaults)
        let ca = try XCTUnwrap(BrowserAuthority(Data(Self.root.utf8)))
        XCTAssertNil(host.add(ca))
        XCTAssertNotNil(host.add(ca))
        XCTAssertEqual(MacBrowserAuthorities(defaults: defaults).items.map(\.der), [ca.der])
        host.remove(id: ca.id)
        XCTAssertTrue(MacBrowserAuthorities(defaults: defaults).items.isEmpty)
    }
    #endif
}
