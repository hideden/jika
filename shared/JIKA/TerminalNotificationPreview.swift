import CryptoKit
import Foundation

/// Notification Service Extension and app share only this format, not an
/// identity, the pairing database, a general-purpose decryptor, or tab IDs.
struct TerminalNotificationPreview: Codable {
    let message: String
    let expires: Int
    let signalDigest: Data
    enum Template: String, Codable { case home, screen, files, browser }
    var template: Template? = nil

    struct Key: Codable, Equatable {
        let privateKey: Data
        let macVerifier: Data

        init(macVerifier: Data) {
            privateKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            self.macVerifier = macVerifier
        }

        var publicKey: Data? {
            try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation
        }
    }

    private enum Failure: Error { case invalid }
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    private static let context = Data("jika.terminal.preview.v1".utf8)
    private static let signatureContext = Data("jika.terminal.preview.signature.v1.".utf8)

    static func validText(_ text: String) -> Bool {
        text.utf8.count <= 320 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !text.unicodeScalars.contains {
                $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
                $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
            }
    }

    static func keyID(for subscription: UUID) -> Data {
        Data(SHA256.hash(data: Data(subscription.uuidString.lowercased().utf8)))
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// The outer routing signal stays opaque. Its digest prevents substituting
    /// a valid banner from a different event, tab or delivery.
    static func seal(message: String, expires: Int, signal: String, subscription: UUID, publicKey: Data,
                     template: Template? = nil, sign: (String) throws -> Data) throws -> String {
        guard validText(message) else { throw Failure.invalid }
        let value = Self(message: message, expires: expires, signalDigest: Data(SHA256.hash(data: Data(signal.utf8))),
                         template: template)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(value)
        let signature = try sign(encode(payload))
        guard signature.count == 64 else { throw Failure.invalid }
        let id = keyID(for: subscription)
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: suite, info: context + id)
        let sealed = try sender.seal(signature + payload)
        return encode(id + sender.encapsulatedKey + sealed)
    }

    static func open(_ encoded: String, signal: String, now: Date = Date(),
                     key: (Data) -> Key?) throws -> String {
        guard (1...1400).contains(encoded.utf8.count), (1...3000).contains(signal.utf8.count) else { throw Failure.invalid }
        let base = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: base + padding), bytes.count > 144,
              encode(bytes) == encoded else { throw Failure.invalid }
        let id = Data(bytes.prefix(32))
        guard let record = key(id) else { throw Failure.invalid }
        let secret = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey)
        var recipient = try HPKE.Recipient(privateKey: secret, ciphersuite: suite, info: context + id,
                                           encapsulatedKey: Data(bytes[32..<64]))
        let plaintext = try recipient.open(bytes.dropFirst(64))
        guard plaintext.count > 64 else { throw Failure.invalid }
        let body = Data(plaintext.dropFirst(64))
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: record.macVerifier)
        guard verifier.isValidSignature(plaintext.prefix(64), for: signatureContext + Data(encode(body).utf8)) else {
            throw Failure.invalid
        }
        let value = try JSONDecoder().decode(Self.self, from: body)
        let remaining = Double(value.expires) - now.timeIntervalSince1970
        guard remaining > 0, remaining <= 330, validText(value.message),
              value.signalDigest == Data(SHA256.hash(data: Data(signal.utf8))) else { throw Failure.invalid }
        // Only a signed, allowlisted template may select a string from the
        // containing app's catalog. User text is always rendered literally.
        guard let template = value.template else { return value.message }
        let root = Bundle.main.bundleURL
        let bundle = root.pathExtension == "appex" ?
            Bundle(url: root.deletingLastPathComponent().deletingLastPathComponent()) : Bundle.main
        return bundle?.localizedString(forKey: "notification.open." + template.rawValue,
                                       value: value.message, table: nil) ?? value.message
    }
}
