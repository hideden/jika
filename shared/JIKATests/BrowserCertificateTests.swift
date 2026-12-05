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
