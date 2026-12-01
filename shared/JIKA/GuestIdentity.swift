import CryptoKit
import Foundation

@MainActor
enum GuestIdentity {
    static let invitationLifetime: TimeInterval = 300
    private static let maximumClockSkew: TimeInterval = 30
    private static let maximumWireSDPBytes = JIKAProtocolSDP.maximumSDPBytes + JIKAProtocolSDP.maximumAttributeBytes
    private static let signatureBytes = 64
    private static let publicKeyBytes = 32
    private static let keyBundleBytes = publicKeyBytes * 2
    private static let encapsulatedKeyBytes = 32
    private static let authenticationTagBytes = 16
    private static let invitationIDBytes = 16
    private static let timestampBytes = 5
    private static let comparisonFlag: UInt8 = 1
    private static let compressedFlag: UInt8 = 2
    private static let invitationPrefix = SignalQR.Kind.guestInvitation.prefix
    private static let offerPrefix = SignalQR.Kind.guestOffer.prefix
    private static let answerPrefix = SignalQR.Kind.guestAnswer.prefix
    private static let invitationContext = Data("JIKA/guest/v2/invitation".utf8)
    private static let offerContext = Data("JIKA/guest/v2/offer".utf8)
    private static let answerContext = Data("JIKA/guest/v2/answer".utf8)
    private static let comparisonContext = Data("JIKA/guest/v2/comparison".utf8)
    private static let manualOfferContext = Data("JIKA/manual-guest/v1/offer".utf8)
    private static let manualAnswerContext = Data("JIKA/manual-guest/v1/answer".utf8)
    private static let manualComparisonContext = Data("JIKA/manual-guest/v1/comparison".utf8)
    private static let manualOfferPrefix = "JMO1."
    private static let manualAnswerPrefix = "JMA1."
    private static let comparisonAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let maximumTimestamp: UInt64 = 1 << (timestampBytes * 8)

    struct Invitation {
        let id: UUID
        let expiresAt: Date
        let token: String
        fileprivate let issuedAt: Date
        fileprivate let peer: PublicKeys
        fileprivate let digest: Data

        @MainActor
        fileprivate func checkValidity(at now: Date) throws {
            let age = now.timeIntervalSince(issuedAt)
            guard age >= -GuestIdentity.maximumClockSkew, now < expiresAt else { throw Failure.expired }
        }
    }

    struct Offer {
        let sdp: String
        let comparisonCode: String
        let requiresComparison: Bool
    }

    enum Failure: LocalizedError {
        case invalidInvitation, expired, invalidMessage, wrongPhase

        var errorDescription: String? {
            switch self {
            case .invalidInvitation: return L("guest.invitation.unreadable")
            case .expired: return L("guest.invitation.check.expiration")
            case .invalidMessage: return L("guest.connection.details.invalid")
            case .wrongPhase: return L("guest.exchange.ended")
            }
        }
    }

    @MainActor
    final class Host {
        private enum Phase {
            case waiting(LocalKeys)
            case offered(LocalKeys, PublicKeys, Data, protocolVersion: Int)
            case finished
        }

        let invitation: Invitation
        private(set) var signalingKeys: ConnectionSignaling?
        private var phase: Phase

        init(now: Date = .now) throws {
            let keys = LocalKeys()
            invitation = try GuestIdentity.makeInvitation(keys: keys, now: now)
            phase = .waiting(keys)
        }

        func readOffer(_ token: String, now: Date = .now) throws -> Offer {
            try checkValidity(at: now)
            guard case let .waiting(keys) = phase else { throw Failure.wrongPhase }
            let wire = try GuestIdentity.decode(token, prefix: offerPrefix, maximumBytes: keyBundleBytes + maximumSealedBytes)
            guard wire.count > keyBundleBytes, let viewer = PublicKeys(wire: wire.prefix(keyBundleBytes)) else {
                throw Failure.invalidMessage
            }
            let info = offerContext + invitation.digest + viewer.wire + invitation.peer.wire
            let message = try GuestIdentity.open(wire.dropFirst(keyBundleBytes), sender: viewer, recipient: keys, info: info)
            let offer = try GuestIdentity.readOfferSDP(message.sdp)
            let digest = Data(SHA256.hash(data: wire))
            let comparison = try GuestIdentity.comparisonCode(local: keys, peer: viewer, invitation: invitation,
                                                              offerDigest: digest)
            signalingKeys = GuestIdentity.signalingKeys(local: keys, peer: viewer)
            phase = .offered(keys, viewer, digest, protocolVersion: offer.version)
            return Offer(sdp: offer.sdp, comparisonCode: comparison, requiresComparison: message.requiresComparison)
        }

        func makeAnswer(sdp: String, requiresComparison: Bool = false, now: Date = .now) throws -> String {
            try checkValidity(at: now)
            guard case let .offered(keys, viewer, offerDigest, version) = phase else { throw Failure.wrongPhase }
            let info = answerContext + invitation.digest + offerDigest + invitation.peer.wire + viewer.wire
            let description = try JIKAProtocolSDP.answer(sdp, selected: version)
            let wire = try GuestIdentity.seal(description, requiresComparison: requiresComparison, sender: keys, recipient: viewer, info: info)
            phase = .finished
            return GuestIdentity.encode(wire, prefix: answerPrefix)
        }

        func invalidate() {
            signalingKeys = nil
            phase = .finished
        }

        private func checkValidity(at now: Date) throws {
            do {
                try invitation.checkValidity(at: now)
            } catch {
                invalidate()
                throw error
            }
        }
    }

    @MainActor
    final class Viewer {
        private enum Phase {
            case waiting(LocalKeys)
            case offered(LocalKeys, Data)
            case finished
        }

        let invitation: Invitation
        private(set) var signalingKeys: ConnectionSignaling?
        private(set) var comparisonCode: String?
        private(set) var hostRequiresComparison = false
        private let offeredVersions = JIKAProtocolVersion.supported
        private var phase: Phase

        init(invitation: Invitation, now: Date = .now) throws {
            try invitation.checkValidity(at: now)
            self.invitation = invitation
            phase = .waiting(LocalKeys())
        }

        func makeOffer(sdp: String, requiresComparison: Bool = false, now: Date = .now) throws -> String {
            try checkValidity(at: now)
            guard case let .waiting(keys) = phase else { throw Failure.wrongPhase }
            let viewer = keys.publicKeys
            let info = offerContext + invitation.digest + viewer.wire + invitation.peer.wire
            let description = try JIKAProtocolSDP.offer(sdp, supported: offeredVersions)
            let wire = viewer.wire + (try GuestIdentity.seal(description, requiresComparison: requiresComparison,
                                                             sender: keys, recipient: invitation.peer, info: info))
            let digest = Data(SHA256.hash(data: wire))
            comparisonCode = try GuestIdentity.comparisonCode(local: keys, peer: invitation.peer, invitation: invitation,
                                                              offerDigest: digest)
            phase = .offered(keys, digest)
            return GuestIdentity.encode(wire, prefix: offerPrefix)
        }

        func readAnswer(_ token: String, now: Date = .now) throws -> String {
            try checkValidity(at: now)
            guard case let .offered(keys, offerDigest) = phase else { throw Failure.wrongPhase }
            let wire = try GuestIdentity.decode(token, prefix: answerPrefix, maximumBytes: maximumSealedBytes)
            let info = answerContext + invitation.digest + offerDigest + invitation.peer.wire + keys.publicKeys.wire
            let message = try GuestIdentity.open(wire, sender: invitation.peer, recipient: keys, info: info)
            let sdp = try GuestIdentity.readAnswerSDP(message.sdp, offered: offeredVersions)
            signalingKeys = GuestIdentity.signalingKeys(local: keys, peer: invitation.peer)
            hostRequiresComparison = message.requiresComparison
            phase = .finished
            return sdp
        }

        func invalidate() {
            comparisonCode = nil
            signalingKeys = nil
            phase = .finished
        }

        private func checkValidity(at now: Date) throws {
            do {
                try invitation.checkValidity(at: now)
            } catch {
                invalidate()
                throw error
            }
        }
    }

    private struct LocalKeys {
        let signing = Curve25519.Signing.PrivateKey()
        let agreement = Curve25519.KeyAgreement.PrivateKey()

        var publicKeys: PublicKeys { PublicKeys(signing: signing.publicKey, agreement: agreement.publicKey) }
    }

    /// A first-contact Offer has no recipient key. Its fresh public identity,
    /// expiry and full WebRTC description are signed together for the copied text.
    @MainActor
    final class ManualViewer {
        let expiresAt: Date
        private(set) var signalingKeys: ConnectionSignaling?
        private let issuedAt: Date
        private let timestamp: Data
        private var keys: LocalKeys? = LocalKeys()
        private var offerDigest: Data?
        private let offeredVersions = JIKAProtocolVersion.supported
        private(set) var comparisonCode: String?

        init(now: Date = .now) throws {
            timestamp = try GuestIdentity.timestamp(at: now)
            issuedAt = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
            expiresAt = issuedAt.addingTimeInterval(invitationLifetime)
        }

        func makeOffer(sdp: String, now: Date = .now) throws -> String {
            try checkValidity(at: now)
            guard let keys, offerDigest == nil else { throw Failure.wrongPhase }
            let description = try JIKAProtocolSDP.offer(sdp, supported: offeredVersions)
            let body = timestamp + keys.publicKeys.wire + (try GuestIdentity.pack(description, requiresComparison: true))
            let wire = body + (try keys.signing.signature(for: manualOfferContext + body))
            offerDigest = Data(SHA256.hash(data: wire))
            return GuestIdentity.encode(wire, prefix: manualOfferPrefix)
        }

        func readAnswer(_ token: String, now: Date = .now) throws -> String {
            try checkValidity(at: now)
            guard let keys, let offerDigest else { throw Failure.wrongPhase }
            let wire = try GuestIdentity.decode(token, prefix: manualAnswerPrefix,
                                                 maximumBytes: keyBundleBytes + maximumSealedBytes)
            guard wire.count > keyBundleBytes, let host = PublicKeys(wire: wire.prefix(keyBundleBytes))
            else { throw Failure.invalidMessage }
            let info = manualAnswerContext + offerDigest + host.wire + keys.publicKeys.wire
            let result = try GuestIdentity.open(wire.dropFirst(keyBundleBytes), sender: host, recipient: keys, info: info)
            guard result.requiresComparison else { throw Failure.invalidMessage }
            let sdp = try GuestIdentity.readAnswerSDP(result.sdp, offered: offeredVersions)
            comparisonCode = try GuestIdentity.comparisonCode(local: keys, peer: host, salt: offerDigest,
                info: manualComparisonContext + Data(SHA256.hash(data: wire)))
            signalingKeys = GuestIdentity.signalingKeys(local: keys, peer: host)
            self.keys = nil
            return sdp
        }

        func invalidate() {
            keys = nil
            offerDigest = nil
            comparisonCode = nil
            signalingKeys = nil
        }

        private func checkValidity(at now: Date) throws {
            guard now.timeIntervalSince(issuedAt) >= -maximumClockSkew, now < expiresAt else {
                invalidate()
                throw Failure.expired
            }
        }
    }

    @MainActor
    final class ManualHost {
        let offerSDP: String
        let expiresAt: Date
        private(set) var signalingKeys: ConnectionSignaling?
        private let peer: PublicKeys
        private let offerDigest: Data
        private let protocolVersion: Int
        private var keys: LocalKeys? = LocalKeys()
        private(set) var comparisonCode: String?

        init(offer: String, now: Date = .now) throws {
            let header = timestampBytes + keyBundleBytes
            let wire = try GuestIdentity.decode(offer, prefix: manualOfferPrefix,
                maximumBytes: header + 1 + maximumWireSDPBytes + signatureBytes)
            guard wire.count > header + 1 + signatureBytes,
                  let sender = PublicKeys(wire: wire.dropFirst(timestampBytes).prefix(keyBundleBytes))
            else { throw Failure.invalidMessage }
            let body = wire.dropLast(signatureBytes)
            guard sender.signing.isValidSignature(wire.suffix(signatureBytes), for: manualOfferContext + body)
            else { throw Failure.invalidMessage }
            let seconds = body.prefix(timestampBytes).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let issued = Date(timeIntervalSince1970: TimeInterval(seconds))
            expiresAt = issued.addingTimeInterval(invitationLifetime)
            guard now.timeIntervalSince(issued) >= -maximumClockSkew, now < expiresAt else { throw Failure.expired }
            let description = try GuestIdentity.unpack(body.dropFirst(header))
            guard description.requiresComparison else { throw Failure.invalidMessage }
            let offer = try GuestIdentity.readOfferSDP(description.sdp)
            offerSDP = offer.sdp
            protocolVersion = offer.version
            peer = sender
            offerDigest = Data(SHA256.hash(data: wire))
        }

        func makeAnswer(sdp: String, now: Date = .now) throws -> String {
            guard now < expiresAt, now >= expiresAt.addingTimeInterval(-invitationLifetime - maximumClockSkew) else {
                invalidate()
                throw Failure.expired
            }
            guard let keys else { throw Failure.wrongPhase }
            let host = keys.publicKeys
            let info = manualAnswerContext + offerDigest + host.wire + peer.wire
            let description = try JIKAProtocolSDP.answer(sdp, selected: protocolVersion)
            let wire = host.wire + (try GuestIdentity.seal(description, requiresComparison: true, sender: keys,
                                                          recipient: peer, info: info))
            comparisonCode = try GuestIdentity.comparisonCode(local: keys, peer: peer, salt: offerDigest,
                info: manualComparisonContext + Data(SHA256.hash(data: wire)))
            signalingKeys = GuestIdentity.signalingKeys(local: keys, peer: peer)
            self.keys = nil
            return GuestIdentity.encode(wire, prefix: manualAnswerPrefix)
        }

        func invalidate() {
            keys = nil
            comparisonCode = nil
            signalingKeys = nil
        }
    }

    private static func signalingKeys(local: LocalKeys, peer: PublicKeys) -> ConnectionSignaling {
        ConnectionSignaling(local: .init(signing: local.signing.publicKey, agreement: local.agreement.publicKey),
                            peer: .init(signing: peer.signing, agreement: peer.agreement))
    }

    fileprivate struct PublicKeys {
        let signing: Curve25519.Signing.PublicKey
        let agreement: Curve25519.KeyAgreement.PublicKey

        var wire: Data { signing.rawRepresentation + agreement.rawRepresentation }

        init(signing: Curve25519.Signing.PublicKey, agreement: Curve25519.KeyAgreement.PublicKey) {
            self.signing = signing
            self.agreement = agreement
        }

        @MainActor
        init?(wire: Data) {
            guard wire.count == GuestIdentity.keyBundleBytes,
                  let signing = try? Curve25519.Signing.PublicKey(rawRepresentation: wire.prefix(GuestIdentity.publicKeyBytes)),
                  let agreement = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: wire.suffix(GuestIdentity.publicKeyBytes))
            else { return nil }
            self.init(signing: signing, agreement: agreement)
        }
    }

    private static var maximumSealedBytes: Int {
        signatureBytes + encapsulatedKeyBytes + authenticationTagBytes + 1 + maximumWireSDPBytes
    }

    private static func readOfferSDP(_ description: String) throws -> (sdp: String, version: Int) {
        let offer = try JIKAProtocolSDP.readOffer(description)
        return (offer.sdp, try JIKAProtocolVersion.negotiate(offer.supported))
    }

    private static func readAnswerSDP(_ description: String, offered: [Int]) throws -> String {
        let answer = try JIKAProtocolSDP.readAnswer(description)
        _ = try JIKAProtocolVersion.validateSelection(answer.selected, offered: offered)
        return answer.sdp
    }

    // The self-signed invitation binds its public identity, ID, and deadline.
    // Comparing the code between devices authenticates the person using it.
    static func readInvitation(_ token: String, now: Date = .now) throws -> Invitation {
        let bodyBytes = invitationIDBytes + timestampBytes + keyBundleBytes
        let count = bodyBytes + signatureBytes
        guard let wire = try? decode(token, prefix: invitationPrefix, maximumBytes: count), wire.count == count,
              let peer = PublicKeys(wire: wire.prefix(bodyBytes).suffix(keyBundleBytes)),
              peer.signing.isValidSignature(wire.suffix(signatureBytes),
                                            for: invitationContext + wire.prefix(bodyBytes)) else {
            throw Failure.invalidInvitation
        }
        var idBytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &idBytes) { wire.prefix(invitationIDBytes).copyBytes(to: $0) }
        let id = UUID(uuid: idBytes)
        let timestamp = wire.dropFirst(invitationIDBytes).prefix(timestampBytes)
            .reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let issuedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let invitation = Invitation(id: id, expiresAt: issuedAt.addingTimeInterval(invitationLifetime),
                                    token: encode(wire, prefix: invitationPrefix), issuedAt: issuedAt,
                                    peer: peer, digest: Data(SHA256.hash(data: wire)))
        try invitation.checkValidity(at: now)
        return invitation
    }

    private static func makeInvitation(keys: LocalKeys, now: Date) throws -> Invitation {
        let timestamp = try timestamp(at: now)
        let id = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        let body = id + timestamp + keys.publicKeys.wire
        guard let signature = try? keys.signing.signature(for: invitationContext + body) else {
            throw Failure.invalidInvitation
        }
        return try readInvitation(encode(body + signature, prefix: invitationPrefix), now: now)
    }

    private static func timestamp(at now: Date) throws -> Data {
        let seconds = now.timeIntervalSince1970.rounded(.down)
        guard seconds >= 0, seconds < TimeInterval(maximumTimestamp) else { throw Failure.invalidInvitation }
        return withUnsafeBytes(of: UInt64(seconds).bigEndian) { Data($0.suffix(timestampBytes)) }
    }

    private static func pack(_ sdp: String, requiresComparison: Bool) throws -> Data {
        guard !sdp.isEmpty, sdp.utf8.count <= maximumWireSDPBytes, !sdp.utf8.contains(0) else {
            throw Failure.invalidMessage
        }
        let text = Data(sdp.utf8)
        let compressed = SignalCompression.compress(text)
        var flags: UInt8 = requiresComparison ? comparisonFlag : 0
        if compressed != nil { flags |= compressedFlag }
        return Data([flags]) + (compressed ?? text)
    }

    private static func unpack(_ description: Data) throws -> (sdp: String, requiresComparison: Bool) {
        guard let flags = description.first, flags & ~(comparisonFlag | compressedFlag) == 0 else {
            throw Failure.invalidMessage
        }
        let encoded = description.dropFirst()
        let text = flags & compressedFlag == 0 ? encoded
            : SignalCompression.decompress(encoded, maximumOutputBytes: maximumWireSDPBytes)
        guard let text, !text.isEmpty, text.count <= maximumWireSDPBytes,
              !text.contains(0), let sdp = String(data: text, encoding: .utf8) else { throw Failure.invalidMessage }
        return (sdp, flags & comparisonFlag != 0)
    }

    // The offer header adds the viewer's keys. Each message then contains a
    // signature, the encapsulated HPKE key, and authenticated SDP ciphertext.
    private static func seal(_ sdp: String, requiresComparison: Bool, sender: LocalKeys,
                             recipient: PublicKeys, info: Data) throws -> Data {
        do {
            var hpke = try HPKE.Sender(recipientKey: recipient.agreement, ciphersuite: ConnectionSignaling.cipherSuite,
                                       info: info)
            let sealed = try hpke.seal(pack(sdp, requiresComparison: requiresComparison))
            let body = hpke.encapsulatedKey + sealed
            return try sender.signing.signature(for: info + body) + body
        } catch {
            throw Failure.invalidMessage
        }
    }

    private static func open(_ wire: Data, sender: PublicKeys, recipient: LocalKeys, info: Data) throws
        -> (sdp: String, requiresComparison: Bool) {
        guard wire.count > signatureBytes + encapsulatedKeyBytes + authenticationTagBytes,
              wire.count <= maximumSealedBytes else { throw Failure.invalidMessage }
        let body = wire.dropFirst(signatureBytes)
        guard sender.signing.isValidSignature(wire.prefix(signatureBytes), for: info + body) else {
            throw Failure.invalidMessage
        }
        do {
            var hpke = try HPKE.Recipient(privateKey: recipient.agreement,
                                          ciphersuite: ConnectionSignaling.cipherSuite,
                                          info: info, encapsulatedKey: body.prefix(encapsulatedKeyBytes))
            let plain = try hpke.open(body.dropFirst(encapsulatedKeyBytes))
            return try unpack(plain)
        } catch {
            throw Failure.invalidMessage
        }
    }

    private static func comparisonCode(local: LocalKeys, peer: PublicKeys, invitation: Invitation,
                                       offerDigest: Data) throws -> String {
        try comparisonCode(local: local, peer: peer, salt: invitation.digest, info: comparisonContext + offerDigest)
    }

    private static func comparisonCode(local: LocalKeys, peer: PublicKeys, salt: Data, info: Data) throws -> String {
        guard let shared = try? local.agreement.sharedSecretFromKeyAgreement(with: peer.agreement) else {
            throw Failure.invalidMessage
        }
        let output = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 8)
        let value = output.withUnsafeBytes { bytes in bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } }
        return [44, 24, 4].map { start in
            String((0..<4).reversed().map { index in
                comparisonAlphabet[Int((value >> (start + index * 5)) & 31)]
            })
        }.joined(separator: "-")
    }

    private static func encode(_ wire: Data, prefix: String) -> String {
        prefix + wire.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ token: String, prefix: String, maximumBytes: Int) throws -> Data {
        let maximumTokenBytes = prefix.utf8.count + ((maximumBytes + 2) / 3) * 4
        guard token.utf8.count <= maximumTokenBytes + 16 else { throw Failure.invalidMessage }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix(prefix) else { throw Failure.invalidMessage }
        let payload = value.dropFirst(prefix.count)
        let padding = String(repeating: "=", count: (4 - payload.utf8.count % 4) % 4)
        let base64 = payload.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + padding
        guard let wire = Data(base64Encoded: base64), wire.count <= maximumBytes,
              encode(wire, prefix: prefix) == value else {
            throw Failure.invalidMessage
        }
        return wire
    }
}
