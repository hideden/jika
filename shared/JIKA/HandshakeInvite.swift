import CryptoKit
import Foundation

enum HandshakeIssue: LocalizedError, Equatable {
    case noCommonRoute
    case invalid, expired, existing, differentServer, disabled, inUse, unavailable, declined, cancelled

    var errorDescription: String? {
        switch self {
        case .noCommonRoute: L("registration.no.common.route")
        case .invalid: L("handshake.error.invalid")
        case .expired: L("handshake.error.expired")
        case .existing: L("handshake.error.existing")
        case .differentServer: L("handshake.error.server")
        case .disabled: L("handshake.error.disabled")
        case .inUse: L("handshake.error.busy")
        case .unavailable: L("handshake.error.unavailable")
        case .declined: L("handshake.error.declined")
        case .cancelled: L("handshake.error.cancelled")
        }
    }
}

/// A short-lived capability shared by QR or by a trusted, out-of-band channel.
/// The service gets only the ephemeral caller's public key and opaque envelopes.
struct HandshakeInvite {
    enum Purpose: String {
        case invitation, request, reply

        func signedBytes(_ data: Data) -> Data {
            Data("jika.handshake.\(rawValue).v1\n".utf8) + data
        }
    }

    private struct Ticket: Codable {
        let owner: String
        let card: SignalingCard
        let expires: Int
        let seed: Data
        let versions: [Int]
        var apns: KeyExchangeBridge.PushInvitation?
    }

    private let ticket: Ticket
    let push: KeyExchangeInvite?
    let code: String
    private let binding: Data
    let admissionKey: Curve25519.Signing.PrivateKey
    var card: SignalingCard { ticket.card }
    var owner: String { ticket.owner }
    var expires: Date { Date(timeIntervalSince1970: TimeInterval(ticket.expires)) }
    @MainActor var callerKey: String { SignalSocket.encode(admissionKey.publicKey.rawRepresentation) }
    static let lifetime: TimeInterval = 300

    @MainActor
    static func issue(identity: PairingIdentity, card: SignalingCard, now: Date = .now,
                      push: KeyExchangeBridge.Registration? = nil, method: KeyRegistrationMethod = .qr) throws -> Self {
        guard identity.fingerprint == card.fingerprint else { throw HandshakeIssue.invalid }
        let key = Curve25519.Signing.PrivateKey()
        let expires = Int(now.timeIntervalSince1970 + lifetime)
        let apns = try push.map {
            try KeyExchangeBridge.makePushInvitation(identity: identity, local: $0, method: method, expires: expires)
        }
        let ticket = Ticket(owner: identity.pairingCode, card: card, expires: expires, seed: key.rawRepresentation,
                            versions: JIKAProtocolVersion.supported, apns: apns)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(ticket)
        let signed = try identity.signHandshake(data, purpose: .invitation) + data
        return try Self(code: SignalQR.Kind.handshake.prefix + SignalSocket.encode(signed), now: now)
    }

    @MainActor
    init(code input: String, now: Date = .now) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = SignalQR.Kind.handshake.prefix
        guard text.hasPrefix(prefix), text.utf8.count <= 4096 else { throw HandshakeIssue.invalid }
        let token = String(text.dropFirst(prefix.count))
        guard let bytes = try? APNSGateway.decodeBase64URL(token), bytes.count > 64,
              SignalSocket.encode(bytes) == token else { throw HandshakeIssue.invalid }
        let data = Data(bytes.dropFirst(64))
        guard let ticket = try? JSONDecoder().decode(Ticket.self, from: data), ticket.seed.count == 32,
              let verifier = try? PairingIdentity.pushVerifier(for: ticket.owner),
              verifier.isValidSignature(bytes.prefix(64), for: Purpose.invitation.signedBytes(data)),
              try PairingIdentity.fingerprint(forPairingCode: ticket.owner) == ticket.card.fingerprint else {
            throw HandshakeIssue.invalid
        }
        try ticket.card.validate()
        _ = try JIKAProtocolVersion.negotiate(ticket.versions)
        push = try ticket.apns.map {
            try KeyExchangeBridge.readPushInvitation($0, owner: ticket.owner, expires: ticket.expires,
                                                     versions: ticket.versions, now: now)
        }
        self.ticket = ticket
        admissionKey = try Curve25519.Signing.PrivateKey(rawRepresentation: ticket.seed)
        code = text
        binding = Data(SHA256.hash(data: bytes))
        guard expires > now, expires.timeIntervalSince(now) <= Self.lifetime + 60 else { throw HandshakeIssue.expired }
        guard callerKey != card.room else { throw HandshakeIssue.invalid }
    }

    struct Proof: Codable, Equatable {
        let caller: String
        let attempt: UUID
        var challenge: UUID?
        let version: Int
        var wantsPush: Bool?
    }

    enum Step: String, Codable {
        case hello, challenge, confirm, pending, readyForPush, stored, declined, busy

        var purpose: Purpose {
            switch self {
            case .hello, .confirm: .request
            case .challenge, .pending, .readyForPush, .stored, .declined, .busy: .reply
            }
        }
    }

    struct Message: Codable, Equatable {
        let step: Step
        let proof: Proof
        var grant: APNSGateway.Envelope?

        func validFields(hasPushInvitation: Bool) -> Bool {
            let wantsPush = proof.wantsPush == true
            guard proof.wantsPush == nil || (wantsPush && hasPushInvitation) else { return false }
            switch step {
            case .readyForPush: return wantsPush && grant == nil
            case .confirm: return grant == nil || wantsPush
            case .stored: return (grant != nil) == wantsPush
            default: return grant == nil
            }
        }
    }

    @MainActor
    func request(by identity: PairingIdentity, wantsPush: Bool = false) throws -> Proof {
        guard identity.fingerprint != card.fingerprint else { throw PairingError.ownCode }
        guard !wantsPush || push != nil else { throw HandshakeIssue.invalid }
        return try Proof(caller: identity.pairingCode, attempt: UUID(), version: JIKAProtocolVersion.negotiate(ticket.versions),
                         wantsPush: wantsPush ? true : nil)
    }

    func comparison(_ proof: Proof) throws -> String {
        guard let challenge = proof.challenge else { throw HandshakeIssue.invalid }
        var fields = [proof.caller, proof.attempt.uuidString, challenge.uuidString, String(proof.version)]
        if proof.wantsPush == true { fields.append("bilateral-push-v1") }
        let digest = Data(SHA256.hash(data: Data("jika.handshake.compare.v1\n".utf8) + binding +
                                           Data(fields.joined(separator: "\n").utf8)))
        // Match the 96-bit check used for enrollment by invitation code.
        return stride(from: 0, to: 12, by: 2).map {
            String(format: "%02X%02X", digest[$0], digest[$0 + 1])
        }.joined(separator: " ")
    }

    // Reuse the v1 envelope transport. The invitation (including its private
    // capability), direction and purpose bind both HPKE and the inner proof.
    @MainActor
    func seal(_ step: Step, proof: Proof, by identity: PairingIdentity, grant: APNSGateway.Envelope? = nil) throws -> String {
        let purpose = step.purpose
        let request = purpose == .request
        guard identity.pairingCode == (request ? proof.caller : owner),
              (step == .hello) == (proof.challenge == nil) else { throw HandshakeIssue.invalid }
        let message = Message(step: step, proof: proof, grant: grant)
        guard message.validFields(hasPushInvitation: push != nil) else { throw HandshakeIssue.invalid }
        let body = try JSONEncoder().encode(message)
        let signed = try identity.signHandshake(binding + body, purpose: purpose) + body
        let frame = try identity.sealEnrollment(signed.base64EncodedString(), to: request ? owner : proof.caller,
                                                context: purpose.signedBytes(binding))
        return try "PLS1." + APNSGateway.decodeBase64URL(frame).base64EncodedString()
    }

    @MainActor
    func open(_ token: String, by identity: PairingIdentity, fromHost: Bool) throws -> Message {
        let purpose: Purpose = fromHost ? .reply : .request
        guard token.hasPrefix("PLS1."), token.utf8.count <= 4096,
              let encrypted = Data(base64Encoded: String(token.dropFirst(5))),
              "PLS1." + encrypted.base64EncodedString() == token,
              let plain = try? identity.openEnrollment(SignalSocket.encode(encrypted), context: purpose.signedBytes(binding)),
              let data = Data(base64Encoded: plain), data.count > 64 else { throw HandshakeIssue.invalid }
        let body = Data(data.dropFirst(64))
        guard let message = try? JSONDecoder().decode(Message.self, from: body),
              message.validFields(hasPushInvitation: push != nil),
              message.step.purpose == purpose, (message.step == .hello) == (message.proof.challenge == nil),
              identity.pairingCode == (fromHost ? message.proof.caller : owner),
              let verifier = try? PairingIdentity.pushVerifier(for: fromHost ? owner : message.proof.caller),
              verifier.isValidSignature(data.prefix(64), for: purpose.signedBytes(binding + body)),
              try PairingIdentity.fingerprint(forPairingCode: message.proof.caller) != card.fingerprint else {
            throw HandshakeIssue.invalid
        }
        try JIKAProtocolVersion.validateSelection(message.proof.version, offered: ticket.versions)
        return message
    }
}
