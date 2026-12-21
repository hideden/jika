import CryptoKit
import Foundation

enum KeyExchangeMode: String, Codable {
    case registration, guest

    var qrPrefix: String { self == .registration ? "JKXR1." : "JKXG1." }
}

enum KeyRegistrationMethod: String, Codable {
    case qr, code

    func prefix(for mode: KeyExchangeMode) -> String {
        switch self {
        case .qr: return mode.qrPrefix
        case .code: return mode == .guest ? "JIKA-GUEST1." : "JIKAC1."
        }
    }
}

struct RegistrationFingerprintCheck: Identifiable {
    let id = UUID()
    let ownerFingerprint: String
    let requesterFingerprint: String
    let comparisonCode: String
    var approved = false
    private let transcript: String

    @MainActor init(invite: KeyExchangeInvite, attempt: UUID, requesterCode: String) throws {
        guard invite.mode == .registration, invite.method == .code || invite.isCombined, invite.ownerCode != requesterCode else {
            throw APNSGatewayError.invalidQR
        }
        ownerFingerprint = try PairingIdentity.fingerprint(forPairingCode: invite.ownerCode)
        requesterFingerprint = try PairingIdentity.fingerprint(forPairingCode: requesterCode)
        let fields = ["JIKA/register/compare/v1", invite.ticket.signature, invite.id.uuidString.lowercased(),
                      attempt.uuidString.lowercased(), invite.ownerCode, requesterCode]
        let hash = Data(SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8)))
        transcript = APNSGateway.base64URL(hash)
        // Whoever relays the invitation can try attempts offline until a short code matches, so 96 bits are shown.
        comparisonCode = stride(from: 0, to: 12, by: 2).map {
            String(format: "%02X%02X", hash[$0], hash[$0 + 1])
        }.joined(separator: " ")
    }

    @MainActor func approval(by identity: PairingIdentity) throws -> String {
        APNSGateway.base64URL(try identity.signPushBody(transcript, purpose: .enrollmentConfirmation))
    }

    @MainActor func verify(_ approval: String, by code: String) throws {
        let verifier = try PairingIdentity.pushVerifier(for: code)
        guard approval.utf8.count == 86,
              let signature = try? APNSGateway.decodeBase64URL(approval),
              verifier.isValidSignature(signature, for: APNSGateway.SignaturePurpose.enrollmentConfirmation.signedBytes(transcript)) else {
            throw APNSGatewayError.invalidResponse
        }
    }
}

fileprivate struct ExchangeTicket: Codable {
    let owner: String?
    let id: String
    let mode: KeyExchangeMode
    let topic: String
    let token: String
    let environment: String
    let expires: Int
    let inviter: String
    let context: String
    var transport: String?
    var macAlerts: Bool?
    var supportedProtocolVersions: [Int]?
    var deliveryTopic: String?
}

fileprivate struct ExchangeProof: Codable {
    let id: String
    let attempt: String
    let ticket: String
    let mode: KeyExchangeMode
    let role: String
    let op: String
    var digest: String?
    var reply: String?
}

struct KeyExchangeNotice {
    let id: UUID
    let attempt: UUID
    let mode: KeyExchangeMode
    let frame: String?
    var isEnrollment: Bool { proof.op == "enroll" }
    var isAnswer: Bool { proof.op == "channel-answer" }
    fileprivate let envelope: APNSGateway.Envelope
    fileprivate let proof: ExchangeProof

    init?(userInfo: [AnyHashable: Any]) {
        guard let data = userInfo["x"] as? [String: Any], let body = data["body"] as? String,
              let signature = data["signature"] as? String, body.utf8.count <= 1536, signature.utf8.count == 86,
              let bytes = try? APNSGateway.decodeBase64URL(body),
              let proof = try? JSONDecoder().decode(ExchangeProof.self, from: bytes),
              let id = UUID(uuidString: proof.id), let attempt = UUID(uuidString: proof.attempt),
              let frame = userInfo["frame"] as? String, !frame.isEmpty, frame.utf8.count <= 4096,
              proof.digest == APNSGateway.base64URL(Data(SHA256.hash(data: Data(frame.utf8)))) else { return nil }
        switch (proof.role, proof.op) {
        case ("phone", "enroll") where proof.mode == .registration && proof.reply == nil,
             ("phone", "channel-offer") where proof.reply == nil,
             ("mac", "channel-answer") where proof.reply?.utf8.count == 86: break
        default: return nil
        }
        self.frame = frame
        self.id = id
        self.attempt = attempt
        self.proof = proof
        mode = proof.mode
        envelope = .init(body: body, signature: signature)
    }
}

struct KeyExchangeInvite: Identifiable {
    let id: UUID
    let mode: KeyExchangeMode
    let method: KeyRegistrationMethod
    fileprivate(set) var isCombined = false
    let qr: String
    let ownerCode: String
    let guestCode: String?
    let expires: Date
    let gatewayURL: URL
    let supportsBilateralPush: Bool
    let supportsDirectChannel: Bool
    let negotiatedProtocolVersion: Int
    let environment: String
    let topic: String
    fileprivate let destinationID: String?
    fileprivate let seed: Data
    fileprivate let ticket: APNSGateway.Envelope

    func matchesRegistration(_ local: APNSGateway.LocalRegistration) -> Bool {
        guard let payload = try? APNSGateway.decodeBase64URL(ticket.body),
              let fields = try? JSONDecoder().decode(ExchangeTicket.self, from: payload) else { return false }
        return fields.token == local.token && fields.environment == local.environment
    }

    func validateReplyVersion(_ value: Int?) throws {
        let selected = try JIKAProtocolVersion.validateSelection(value, offered: JIKAProtocolVersion.supported)
        guard selected == negotiatedProtocolVersion else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
    }

    func encryptionContext(attempt: UUID, reply: Bool) -> Data {
        Data(["JIKA/registration-push/v1", ticket.signature, attempt.uuidString.lowercased(),
              reply ? "reply" : "hello"].joined(separator: "\u{0}").utf8)
    }

    func accepts(_ notice: KeyExchangeNotice) -> Bool {
        guard Date.now < expires, id == notice.id, mode == notice.mode, ticket.signature == notice.proof.ticket,
              notice.proof.role == "phone", notice.isEnrollment ? supportsBilateralPush : supportsDirectChannel,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
              let signature = try? APNSGateway.decodeBase64URL(notice.envelope.signature) else { return false }
        return key.publicKey.isValidSignature(signature, for: APNSGateway.SignaturePurpose.exchangePhone.signedBytes(notice.envelope.body))
    }
}

@MainActor
enum KeyExchangeBridge {
    private struct QR: Codable {
        let ownerCode: String
        let gateway: String
        let guestCode: String?
        let seed: String
        let ticket: APNSGateway.Envelope
    }

    private struct Wire: Encodable {
        let ticket: APNSGateway.Envelope
        let proof: APNSGateway.Envelope
        let role: String
        var frame: String?
        var reply: APNSGateway.Envelope?
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        APNSGateway.base64URL(try JSONEncoder().encode(value))
    }

    private static func context(gateway: URL, ownerCode: String, guestCode: String?, mode: KeyExchangeMode, method: KeyRegistrationMethod) -> String {
        let domain: String
        switch (mode, method) {
        case (_, .qr): domain = "JIKA/exchange/QR/v1"
        case (.registration, .code): domain = "JIKA/exchange/code/v1"
        case (.guest, .code): domain = "JIKA/exchange/guest-code/v1"
        }
        let fields = [domain, gateway.absoluteString, ownerCode, guestCode ?? ""]
        return APNSGateway.base64URL(Data(SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))))
    }

    /// Only the variable fields of a v1 registration ticket travel in a joint
    /// invitation. The gateway is pinned by the APNs environment. The owner,
    /// expiration and versions are already signed by the outer invitation.
    struct PushInvitation: Codable {
        let id: UUID
        let environment: String
        let deliveryTopic: String?
        let token: String
        let seed: Data
        let method: KeyRegistrationMethod
        let signature: String
    }

    static func makePushInvitation(identity: PairingIdentity, local: Registration, method: KeyRegistrationMethod,
                                   expires: Int) throws -> PushInvitation {
        try APNSGateway.validateRegistration(token: local.token, environment: local.environment)
        guard APNSGateway.App(topic: local.topic, environment: local.environment) == .mac else {
            throw APNSGatewayError.invalidToken
        }
        let seed = Curve25519.Signing.PrivateKey()
        let id = UUID()
        let gateway = try APNSGateway.endpointURL(APNSGateway.serviceURL(for: local.environment))
        let body = try ticketBody(owner: identity.pairingCode, id: id, mode: .registration, token: local.token,
                                  environment: local.environment, expires: expires, seed: seed, gateway: gateway,
                                  guestCode: nil, method: method, bilateral: true, topic: local.topic,
                                  versions: JIKAProtocolVersion.supported)
        return try PushInvitation(id: id, environment: local.environment,
                                  deliveryTopic: APNSGateway.App.mac.deliveryOverride(for: local.topic),
                                  token: local.token, seed: seed.rawRepresentation, method: method,
                                  signature: APNSGateway.base64URL(identity.signPushBody(body, purpose: .exchangeTicket)))
    }

    static func readPushInvitation(_ push: PushInvitation, owner: String, expires: Int,
                                   versions: [Int], now: Date) throws -> KeyExchangeInvite {
        let gateway = try APNSGateway.endpointURL(APNSGateway.serviceURL(for: push.environment))
        guard push.seed.count == 32, push.signature.utf8.count == 86,
              APNSGateway.App(topic: APNSGateway.App.mac.rawValue, environment: push.environment,
                              deliveryTopic: push.deliveryTopic) == .mac else { throw APNSGatewayError.invalidQR }
        let seed = try Curve25519.Signing.PrivateKey(rawRepresentation: push.seed)
        let body = try ticketBody(owner: owner, id: push.id, mode: .registration, token: push.token,
                                  environment: push.environment, expires: expires, seed: seed, gateway: gateway,
                                  guestCode: nil, method: push.method, bilateral: true,
                                  topic: push.deliveryTopic ?? APNSGateway.App.mac.rawValue, versions: versions)
        let qr = QR(ownerCode: owner, gateway: gateway.absoluteString, guestCode: nil,
                    seed: APNSGateway.base64URL(push.seed), ticket: .init(body: body, signature: push.signature))
        var invite = try readInvite(push.method.prefix(for: .registration) + encode(qr),
                                    mode: .registration, method: push.method, now: now)
        invite.isCombined = true
        return invite
    }

    private static func ticketBody(owner: String, id: UUID, mode: KeyExchangeMode, token: String,
                                   environment: String, expires: Int, seed: Curve25519.Signing.PrivateKey,
                                   gateway: URL, guestCode: String?, method: KeyRegistrationMethod,
                                   bilateral: Bool, topic: String, versions: [Int]) throws -> String {
        let key = try PairingIdentity.pushVerifier(for: owner)
        let ticket = ExchangeTicket(owner: APNSGateway.base64URL(key.rawRepresentation), id: id.uuidString.lowercased(),
                                    mode: mode, topic: APNSGateway.App.mac.rawValue, token: token,
                                    environment: environment, expires: expires,
                                    inviter: APNSGateway.base64URL(seed.publicKey.rawRepresentation),
                                    context: context(gateway: gateway, ownerCode: owner, guestCode: guestCode, mode: mode, method: method),
                                    transport: bilateral && mode == .registration && method == .qr ? "push-v1" : "channel-v1",
                                    macAlerts: true, supportedProtocolVersions: versions,
                                    deliveryTopic: APNSGateway.App.mac.deliveryOverride(for: topic))
        // The receiving client reconstructs these exact signed bytes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try APNSGateway.base64URL(encoder.encode(ticket))
    }

    static func makeInvite(identity: PairingIdentity, token: String, environment: String, gatewayURL: String,
                           mode: KeyExchangeMode, guestCode: String? = nil, method: KeyRegistrationMethod = .qr,
                           bilateral: Bool = true, topic: String = APNSGateway.macTopic) throws -> KeyExchangeInvite {
        try APNSGateway.validateRegistration(token: token, environment: environment)
        let gateway = try APNSGateway.endpointURL(gatewayURL)
        guard APNSGateway.App(topic: topic, environment: environment) == .mac, (mode == .guest) == (guestCode != nil) else { throw APNSGatewayError.invalidQR }
        let seed = Curve25519.Signing.PrivateKey()
        let id = UUID()
        let expires = Int(Date.now.timeIntervalSince1970) + 300
        let body = try ticketBody(owner: identity.pairingCode, id: id, mode: mode, token: token,
                                  environment: environment, expires: expires, seed: seed, gateway: gateway,
                                  guestCode: guestCode, method: method, bilateral: bilateral, topic: topic,
                                  versions: JIKAProtocolVersion.supported)
        let signature = try identity.signPushBody(body, purpose: .exchangeTicket)
        let envelope = APNSGateway.Envelope(body: body, signature: APNSGateway.base64URL(signature))
        let qr = QR(ownerCode: identity.pairingCode, gateway: gateway.absoluteString, guestCode: guestCode,
                    seed: APNSGateway.base64URL(seed.rawRepresentation), ticket: envelope)
        return try readInvite(method.prefix(for: mode) + encode(qr), mode: mode, method: method)
    }

    static func readInvite(_ text: String, mode: KeyExchangeMode, method: KeyRegistrationMethod = .qr, now: Date = .now) throws -> KeyExchangeInvite {
        let prefix = method.prefix(for: mode)
        guard text.utf8.count <= 8192, text.hasPrefix(prefix),
              let qrData = try? APNSGateway.decodeBase64URL(String(text.dropFirst(prefix.count))),
              let qr = try? JSONDecoder().decode(QR.self, from: qrData),
              let body = try? APNSGateway.decodeBase64URL(qr.ticket.body),
              let ticket = try? JSONDecoder().decode(ExchangeTicket.self, from: body),
              let seed = try? APNSGateway.decodeBase64URL(qr.seed),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
              ticket.mode == mode, APNSGateway.App(topic: ticket.topic, environment: ticket.environment, deliveryTopic: ticket.deliveryTopic) == .mac,
              ticket.inviter == APNSGateway.base64URL(key.publicKey.rawRepresentation),
              let id = UUID(uuidString: ticket.id), (mode == .guest) == (qr.guestCode != nil) else {
            throw APNSGatewayError.invalidQR
        }
        let owner = try PairingIdentity.pushVerifier(for: qr.ownerCode)
        let signature = try APNSGateway.decodeBase64URL(qr.ticket.signature)
        let gateway = try APNSGateway.endpointURL(qr.gateway)
        guard APNSGateway.isFirstParty(gateway) else { throw APNSGatewayError.invalidURL }
        guard ticket.owner == nil || ticket.owner == APNSGateway.base64URL(owner.rawRepresentation),
              ticket.transport == nil || (ticket.owner != nil && (ticket.transport == "channel-v1" ||
                  (ticket.transport == "push-v1" && mode == .registration && method == .qr))),
              ticket.context == context(gateway: gateway, ownerCode: qr.ownerCode, guestCode: qr.guestCode, mode: mode, method: method),
              owner.isValidSignature(signature, for: APNSGateway.SignaturePurpose.exchangeTicket.signedBytes(qr.ticket.body))
        else { throw APNSGatewayError.invalidQR }
        try APNSGateway.validateRegistration(token: ticket.token, environment: ticket.environment)
        let expires = Date(timeIntervalSince1970: TimeInterval(ticket.expires))
        guard expires > now, expires.timeIntervalSince(now) <= 330 else { throw APNSGatewayError.expired }
        let version = try JIKAProtocolVersion.negotiate(ticket.supportedProtocolVersions)
        return .init(id: id, mode: mode, method: method, qr: text, ownerCode: qr.ownerCode, guestCode: qr.guestCode,
                     expires: expires, gatewayURL: gateway, supportsBilateralPush: ticket.transport == "push-v1",
                     supportsDirectChannel: ticket.transport == "channel-v1",
                     negotiatedProtocolVersion: version, environment: ticket.environment, topic: ticket.deliveryTopic ?? ticket.topic,
                     destinationID: APNSGateway.diagnosticDestinationID(token: ticket.token, environment: ticket.environment),
                     seed: seed, ticket: qr.ticket)
    }

    typealias Registration = (token: String, environment: String, topic: String)
    typealias Submit = @MainActor (URLRequest) async throws -> HTTPURLResponse
    static var localRegistration: Registration?
    private static var waiting: [UUID: KeyExchangeChannel] = [:]

    fileprivate struct ReturnGrant: Codable {
        let owner, sender, ticket, attempt, purpose, topic, token, environment: String
        let expires: Int
        var macAlerts: Bool?
        var deliveryTopic: String?
    }

    private static func returnTicket(for invite: KeyExchangeInvite, attempt: UUID, registration: Registration) throws -> APNSGateway.Envelope {
        try APNSGateway.validateRegistration(token: registration.token, environment: registration.environment)
        guard let target = APNSGateway.App(topic: registration.topic, environment: registration.environment) else {
            throw APNSGatewayError.invalidToken
        }
        let ephemeral = Curve25519.Signing.PrivateKey()
        let owner = try PairingIdentity.pushVerifier(for: invite.ownerCode)
        let grant = ReturnGrant(owner: APNSGateway.base64URL(ephemeral.publicKey.rawRepresentation),
                                sender: APNSGateway.base64URL(owner.rawRepresentation), ticket: invite.ticket.signature,
                                attempt: attempt.uuidString.lowercased(), purpose: "exchange-return", topic: target.rawValue,
                                token: registration.token, environment: registration.environment,
                                expires: Int(invite.expires.timeIntervalSince1970),
                                macAlerts: target == .mac ? true : nil, deliveryTopic: target.deliveryOverride(for: registration.topic))
        let body = try encode(grant)
        let signature = try ephemeral.signature(for: APNSGateway.SignaturePurpose.grant.signedBytes(body))
        return .init(body: body, signature: APNSGateway.base64URL(signature))
    }

    private static func verifiedReturnGrant(_ reply: APNSGateway.Envelope, invite: KeyExchangeInvite, attempt: UUID) throws -> ReturnGrant {
        let grant = try JSONDecoder().decode(ReturnGrant.self, from: APNSGateway.decodeBase64URL(reply.body))
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: APNSGateway.decodeBase64URL(grant.owner))
        let host = try PairingIdentity.pushVerifier(for: invite.ownerCode)
        guard grant.ticket == invite.ticket.signature, grant.sender == APNSGateway.base64URL(host.rawRepresentation),
              grant.attempt == attempt.uuidString.lowercased(), grant.purpose == "exchange-return",
              grant.expires == Int(invite.expires.timeIntervalSince1970),
              APNSGateway.App(topic: grant.topic, environment: grant.environment, deliveryTopic: grant.deliveryTopic) != nil,
              key.isValidSignature(try APNSGateway.decodeBase64URL(reply.signature),
                                   for: APNSGateway.SignaturePurpose.grant.signedBytes(reply.body)) else { throw APNSGatewayError.invalidResponse }
        try APNSGateway.validateRegistration(token: grant.token, environment: grant.environment)
        return grant
    }

    static func request(invite: KeyExchangeInvite, attempt: UUID, op: String,
                        identity: PairingIdentity?, frame: String? = nil, reply: APNSGateway.Envelope? = nil) throws -> URLRequest {
        guard invite.expires > .now else { throw APNSGatewayError.expired }
        guard let frame, !frame.isEmpty else { throw APNSGatewayError.invalidResponse }
        let environment: String
        let destinationID: String?
        let topic: String
        switch op {
        case "enroll" where invite.supportsBilateralPush && identity == nil && reply == nil,
             "channel-offer" where invite.supportsDirectChannel && identity == nil && reply == nil:
            environment = invite.environment
            destinationID = invite.destinationID
            topic = invite.topic
        case "channel-answer" where invite.supportsDirectChannel && identity != nil:
            guard let reply else { throw APNSGatewayError.invalidResponse }
            let grant = try verifiedReturnGrant(reply, invite: invite, attempt: attempt)
            environment = grant.environment
            destinationID = APNSGateway.diagnosticDestinationID(token: grant.token, environment: environment)
            topic = grant.deliveryTopic ?? grant.topic
        default: throw APNSGatewayError.invalidResponse
        }
        let role = identity == nil ? "phone" : "mac"
        let proof = ExchangeProof(id: invite.id.uuidString.lowercased(), attempt: attempt.uuidString.lowercased(),
                                  ticket: invite.ticket.signature, mode: invite.mode, role: role, op: op,
                                  digest: APNSGateway.base64URL(Data(SHA256.hash(data: Data(frame.utf8)))), reply: reply?.signature)
        let body = try encode(proof)
        let signature: Data
        if let identity {
            guard invite.ownerCode == identity.pairingCode else { throw APNSGatewayError.wrongDevice }
            signature = try identity.signPushBody(body, purpose: .exchangeMac)
        } else {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: invite.seed)
            signature = try key.signature(for: APNSGateway.SignaturePurpose.exchangePhone.signedBytes(body))
        }
        let wire = Wire(ticket: invite.ticket, proof: .init(body: body, signature: APNSGateway.base64URL(signature)),
                        role: role, frame: frame, reply: reply)
        let payload: [String: Any] = ["aps": ["content-available": 1], "frame": frame,
                                      "x": ["body": wire.proof.body, "signature": wire.proof.signature]]
        guard try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]).count <= 4096 else {
            throw APNSGatewayError.tooLarge
        }
        let gateway = try APNSGateway.transportEndpoint(invite.gatewayURL, environment: invite.environment)
        let hosted = try APNSGateway.endpointURL(APNSGateway.serviceURL(for: invite.environment))
        let destination = gateway == hosted ? try APNSGateway.endpointURL(APNSGateway.serviceURL(for: environment)) : gateway
        var url = URLComponents(url: destination, resolvingAgainstBaseURL: false)
        url?.path = "/exchange/notify"
        guard let endpoint = url?.url else { throw APNSGatewayError.invalidURL }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(wire)
        request.timeoutInterval = min(20, invite.expires.timeIntervalSinceNow)
#if DEBUG
        if op == "channel-offer", invite.mode == .registration, invite.method == .code, environment == "sandbox" {
            APNSGateway.requestDeliveryID(in: &request)
        }
#endif
        APNSGateway.logPrepared(request, operation: op, destinationID: destinationID, topic: topic,
                                environment: environment, session: attempt)
        return request
    }

    static func receive(_ info: [AnyHashable: Any]) -> Bool {
        guard let notice = KeyExchangeNotice(userInfo: info), notice.proof.op == "channel-answer",
              let channel = waiting[notice.attempt] else { return false }
        return channel.accept(notice)
    }

    static func openPhone(_ invite: KeyExchangeInvite, stunURL: String? = nil, registration: Registration? = nil,
                          transport suppliedTransport: Transport? = nil,
                          submit: Submit = { try await APNSGateway.sendRequest($0) }) async throws -> KeyExchangeChannel {
        guard invite.supportsDirectChannel else { throw APNSGatewayError.invalidQR }
        guard let local = registration ?? localRegistration else { throw APNSGatewayError.invalidToken }
        let attempt = UUID()
        let reply = try returnTicket(for: invite, attempt: attempt, registration: local)
        let transport = suppliedTransport ?? Transport()
        let channel = KeyExchangeChannel(transport: transport, invite: invite, attempt: attempt, host: false, reply: reply)
        waiting[attempt] = channel
        defer { waiting.removeValue(forKey: attempt) }
        do {
            let sdp = try await transport.exchangeDescription(answering: nil, stunURL: stunURL)
            let offer = try channel.sealDescription(sdp, reply: reply)
            let request = try request(invite: invite, attempt: attempt, op: "channel-offer", identity: nil, frame: offer)
            try Task.checkCancellation()
            _ = try await submit(request)
            let answer = try await channel.answer()
            try Task.checkCancellation()
            try await transport.acceptAnswer(sdp: answer)
            try await channel.waitForConnection()
            return channel
        } catch { channel.close(); throw error }
    }

    static func openMac(_ invite: KeyExchangeInvite, notice: KeyExchangeNotice, identity: PairingIdentity,
                        stunURL: String? = nil, transport suppliedTransport: Transport? = nil,
                        submit: Submit = { try await APNSGateway.sendRequest($0) }) async throws -> KeyExchangeChannel {
        guard invite.supportsDirectChannel, invite.accepts(notice), let frame = notice.frame else { throw APNSGatewayError.invalidQR }
        let transport = suppliedTransport ?? Transport()
        let channel = KeyExchangeChannel(transport: transport, invite: invite, attempt: notice.attempt, host: true, reply: nil)
        do {
            let offer = try channel.openDescription(frame)
            guard let reply = offer.reply else { throw APNSGatewayError.invalidResponse }
            _ = try verifiedReturnGrant(reply, invite: invite, attempt: notice.attempt)
            let version = try JIKAProtocolVersion.negotiate(offer.supportedProtocolVersions)
            let sdp = try await transport.exchangeDescription(answering: offer.sdp, stunURL: stunURL)
            let answer = try channel.sealDescription(sdp, reply: nil, protocolVersion: version)
            let request = try request(invite: invite, attempt: notice.attempt, op: "channel-answer", identity: identity,
                                      frame: answer, reply: reply)
            try Task.checkCancellation()
            _ = try await submit(request)
            try await channel.waitForConnection()
            return channel
        } catch { channel.close(); throw error }
    }
}

/// A distinct key and sequence for each direction authenticate the invitation, attempt and order.
struct KeyExchangeCipher {
    private let key: SymmetricKey
    private var sequence: UInt64 = 0

    init(seed: Data, signature: String, attempt: UUID, role: String) {
        let context = Data(("JIKA/exchange/frame/v1/" + attempt.uuidString.lowercased() + "/" + role).utf8)
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: seed), salt: Data(signature.utf8),
                                     info: context, outputByteCount: 32)
    }

    mutating func seal(_ text: String) throws -> String {
        guard !text.isEmpty, text.utf8.count <= 192 * 1024 else { throw APNSGatewayError.invalidSignal }
        let box = try ChaChaPoly.seal(Data(text.utf8), using: key, authenticating: Data(String(sequence).utf8))
        sequence += 1
        return APNSGateway.base64URL(box.combined)
    }

    mutating func open(_ frame: String) throws -> String {
        guard frame.utf8.count <= 270 * 1024 else { throw APNSGatewayError.invalidResponse }
        let box = try ChaChaPoly.SealedBox(combined: APNSGateway.decodeBase64URL(frame))
        let bytes = try ChaChaPoly.open(box, using: key, authenticating: Data(String(sequence).utf8))
        guard !bytes.isEmpty, bytes.count <= 192 * 1024, let text = String(data: bytes, encoding: .utf8) else {
            throw APNSGatewayError.invalidResponse
        }
        sequence += 1
        return text
    }
}

@MainActor
final class KeyExchangeChannel {
    fileprivate struct Description: Codable {
        let sdp: String
        let reply: APNSGateway.Envelope?
        let supportedProtocolVersions: [Int]?
        let protocolVersion: Int?
    }
    let attempt: UUID
    private let invite: KeyExchangeInvite
    private let transport: Transport
    private let host: Bool
    private let replySignature: String?
    private var outbound: KeyExchangeCipher
    private var inbound: KeyExchangeCipher
    private var expiry: Task<Void, Never>?
    private var closed = false
    private var acceptedAnswer = false
    private var connected = false
    private var received = 0
    private let answers = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let ready = AsyncThrowingStream<Bool, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let messages = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingOldest(24))

    fileprivate init(transport: Transport, invite: KeyExchangeInvite, attempt: UUID, host: Bool, reply: APNSGateway.Envelope?) {
        self.invite = invite
        self.attempt = attempt
        self.transport = transport
        self.host = host
        self.replySignature = reply?.signature
        outbound = KeyExchangeCipher(seed: invite.seed, signature: invite.ticket.signature, attempt: attempt, role: host ? "mac" : "phone")
        inbound = KeyExchangeCipher(seed: invite.seed, signature: invite.ticket.signature, attempt: attempt, role: host ? "phone" : "mac")
        transport.onEvent = { [weak self] event in self?.handle(event) }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, invite.expires.timeIntervalSinceNow))) } catch { return }
            self?.finish(APNSGatewayError.expired)
        }
    }

    private func descriptionCipher(fromHost: Bool) -> KeyExchangeCipher {
        KeyExchangeCipher(seed: invite.seed, signature: invite.ticket.signature, attempt: attempt,
                          role: fromHost ? "bootstrap-host" : "bootstrap-initiator")
    }

    fileprivate func sealDescription(_ sdp: String, reply: APNSGateway.Envelope?, protocolVersion: Int? = nil) throws -> String {
        let bytes = try JSONEncoder().encode(Description(sdp: sdp, reply: reply,
            supportedProtocolVersions: host ? nil : JIKAProtocolVersion.supported, protocolVersion: protocolVersion))
        var cipher = descriptionCipher(fromHost: host)
        let packed = SignalCompression.compress(bytes).map { Data([1]) + $0 } ?? (Data([0]) + bytes)
        return try cipher.seal(APNSGateway.base64URL(packed))
    }

    fileprivate func openDescription(_ frame: String) throws -> Description {
        var cipher = descriptionCipher(fromHost: !host)
        let packed = try APNSGateway.decodeBase64URL(cipher.open(frame))
        let bytes: Data
        switch packed.first {
        case 0: bytes = packed.dropFirst()
        case 1:
            guard let expanded = SignalCompression.decompress(Data(packed.dropFirst()), maximumOutputBytes: 64 * 1024) else {
                throw APNSGatewayError.invalidResponse
            }
            bytes = expanded
        default: throw APNSGatewayError.invalidResponse
        }
        return try JSONDecoder().decode(Description.self, from: bytes)
    }

    fileprivate func accept(_ notice: KeyExchangeNotice) -> Bool {
        guard !closed, !acceptedAnswer, invite.expires > .now, invite.id == notice.id, attempt == notice.attempt,
              notice.proof.op == "channel-answer", notice.proof.ticket == invite.ticket.signature, notice.mode == invite.mode,
              notice.proof.reply == replySignature, let frame = notice.frame,
              let key = try? PairingIdentity.pushVerifier(for: invite.ownerCode),
              let signature = try? APNSGateway.decodeBase64URL(notice.envelope.signature),
              key.isValidSignature(signature, for: APNSGateway.SignaturePurpose.exchangeMac.signedBytes(notice.envelope.body)),
              let description = try? openDescription(frame), description.reply == nil else { return false }
        acceptedAnswer = true
        do {
            try invite.validateReplyVersion(description.protocolVersion)
        } catch {
            finish(error)
            return true
        }
        answers.continuation.yield(description.sdp)
        return true
    }

    fileprivate func answer() async throws -> String {
        var iterator = answers.stream.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        return value
    }

    fileprivate func waitForConnection() async throws {
        var iterator = ready.stream.makeAsyncIterator()
        guard try await iterator.next() == true else { throw CancellationError() }
    }

    private func handle(_ event: TransportEvent) {
        guard !closed else { return }
        switch event {
        case .connected:
            if !connected { connected = true; ready.continuation.yield(true) }
        case .message(let frame):
            do {
                guard received < 24 else { throw APNSGatewayError.invalidResponse }
                messages.continuation.yield(try inbound.open(frame))
                received += 1
            } catch { finish(error) }
        case .disconnected, .failed: finish(APNSGatewayError.invalidResponse)
        default: break
        }
    }

    func send(_ value: String) async throws {
        try Task.checkCancellation()
        guard !closed, invite.expires > .now else { throw APNSGatewayError.expired }
        try await transport.sendExchange(outbound.seal(value))
    }

    func receive() async throws -> String {
        try Task.checkCancellation()
        var iterator = messages.stream.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        return value
    }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true
        expiry?.cancel()
        expiry = nil
        transport.onEvent = nil
        answers.continuation.finish(throwing: error)
        ready.continuation.finish(throwing: error)
        messages.continuation.finish(throwing: error)
        Task { [transport, connected] in
            // Give SCTP time to flush the final delivery receipt before closing the peer connection.
            if connected { try? await Task.sleep(for: .milliseconds(300)) }
            await transport.close()
        }
    }
    func close() { finish(CancellationError()) }
}
