import CryptoKit
import Foundation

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
    private static let encryption = "HPKE（X25519 / HKDF-SHA256 / ChaCha20-Poly1305）"
    static let encryptedDescription = L("Offer・Answer は Ed25519 署名と\(encryption)による暗号化")
    static let manualGuestDescription = L("Offer は Ed25519 署名付きの平文。Answer は Ed25519 署名と\(encryption)による暗号化")
}
