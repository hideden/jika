import CryptoKit
import Foundation

func groupedFingerprint(_ value: String) -> String {
    guard value.allSatisfy(\.isHexDigit) else { return value }
    let digits = Array(value)
    return stride(from: 0, to: digits.count, by: 4).map {
        String(digits[$0..<min($0 + 4, digits.count)])
    }.joined(separator: " ")
}

struct ConnectionPublicKeys: Equatable {
    let fingerprint: String
    let signingKey: String
    let agreementKey: String

    init(signing: Curve25519.Signing.PublicKey, agreement: Curve25519.KeyAgreement.PublicKey) {
        let signingBytes = signing.rawRepresentation
        let agreementBytes = agreement.rawRepresentation
        fingerprint = Self.fingerprint(of: signingBytes + agreementBytes)
        signingKey = signingBytes.base64EncodedString()
        agreementKey = agreementBytes.base64EncodedString()
    }

    static func fingerprint(of publicKeyBundle: Data) -> String {
        SHA256.hash(data: publicKeyBundle).prefix(16).map { String(format: "%02X", $0) }.joined()
    }
}

/// A snapshot of the two public identities used for this signaling exchange.
struct ConnectionSignaling {
    let local: ConnectionPublicKeys
    let peer: ConnectionPublicKeys

    static let cipherSuite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    private static let encryption = L("connection.encryption.suite")
    static let encryptedDescription = L(.exchangeSecurityEncryptedOffer(encryption))
    static let manualGuestDescription = L(.exchangeSecurityPlaintextOffer(encryption))
}
