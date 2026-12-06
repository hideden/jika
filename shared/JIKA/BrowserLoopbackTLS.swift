import CryptoKit
import CryptoTokenKit
import Foundation
import Network
import Security

/// A fresh identity for the viewer's private HTTPS listener. It is never installed
/// in a trust store. WebKit pins it to the active loopback host and port.
final class BrowserLoopbackTLS {
    let certificate: SecCertificate
    let identity: sec_identity_t

    init() throws {
        let signingKey = P256.Signing.PrivateKey()
        let signatureAlgorithm = Self.sequence(Self.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 4, 3, 2])) // ecdsa-with-SHA256
        let curve = Self.sequence(Self.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 2, 1]),
                                  Self.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 3, 1, 7])) // P-256
        let subject = Self.sequence(Self.field(0x31, Self.sequence(Self.oid([0x55, 4, 3]), Self.field(0x0c, Data("localhost".utf8)))))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        let now = Date()
        func date(_ days: Int) -> Data {
            Self.field(0x17, Data(formatter.string(from: now.addingTimeInterval(Double(days) * 86400)).utf8))
        }
        let validity = Self.sequence(date(-1), date(7))
        let names = Self.sequence(Self.field(0x82, Data("localhost".utf8)), Self.field(0x87, Data([127, 0, 0, 1])),
                                  Self.field(0x87, Data(repeating: 0, count: 15) + [1]))
        let serverAuth = Self.sequence(Self.oid([0x2b, 6, 1, 5, 5, 7, 3, 1]))
        let extensions = Self.sequence(Self.sequence(Self.oid([0x55, 0x1d, 0x11]), Self.field(4, names)),
                                       Self.sequence(Self.oid([0x55, 0x1d, 0x25]), Self.field(4, serverAuth)))
        let publicKey = signingKey.publicKey.x963Representation
        var serial = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        serial[0] = (serial[0] & 0x7f) | 1
        let body = Self.sequence(Self.field(0xa0, Self.field(2, Data([2]))), Self.field(2, serial),
                                 signatureAlgorithm, subject, validity, subject,
                                 Self.sequence(curve, Self.bits(publicKey)), Self.field(0xa3, extensions))
        let der = Self.sequence(body, signatureAlgorithm, Self.bits(try signingKey.signature(for: body).derRepresentation))
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecKeyCreateWithData(signingKey.x963Representation as CFData, attrs, nil),
              let pair = SecIdentityCreate(nil, certificate, key), let identity = sec_identity_create(pair) else {
            throw URLError(.secureConnectionFailed)
        }
        self.certificate = certificate
        self.identity = identity
    }

    private static func field(_ tag: UInt64, _ bytes: Data) -> Data { TKBERTLVRecord(tag: tag, value: bytes).data }
    private static func sequence(_ children: Data...) -> Data { field(0x30, children.reduce(Data(), +)) }
    private static func oid(_ bytes: [UInt8]) -> Data { field(6, Data(bytes)) }
    private static func bits(_ bytes: Data) -> Data { field(3, Data([0]) + bytes) }

    func listenerParameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }
}
