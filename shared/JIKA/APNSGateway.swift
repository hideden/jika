import CryptoKit
import Foundation
import Security

enum APNSGatewayError: LocalizedError {
    case invalidQR, wrongDevice, invalidToken, invalidURL, invalidSignal, unpaired, expired, tooLarge
    case gateway(Int, String?), invalidResponse, requiresReregistration, keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidQR: return L("pairing.scan.peer.push.qr")
        case .wrongDevice: return L("pairing.request.wrong.device")
        case .invalidToken: return L("push.registration.incomplete")
        case .invalidURL: return L("push.endpoint.invalid")
        case .invalidSignal: return L("connection.details.unreadable")
        case .unpaired: return L("pairing.peer.push.qr.hint")
        case .expired: return L("connection.request.expired")
        case .tooLarge: return L("connection.push.payload.limit")
        case .requiresReregistration: return L("pairing.protocol.update.required")
        case .invalidResponse: return L("gateway.response.invalid")
        case .gateway(let status, let reason):
            if status == 429 {
                return L("connection.requests.rate.limit")
            }
            if reason == "Unregistered" || reason == "BadDeviceToken" || reason == "DeviceTokenNotForTopic" {
                return L("push.destination.token.invalid")
            }
            return L(.gatewayRequestFailed(status, reason.map { " / " + $0 } ?? ""))
        case .keychain(let error): return L(.pushPairingKeychainError(error))
        }
    }
}

/// Each device stores only its outgoing grant and a hash of its own registration at pairing time.
struct APNSRoute: Codable, Equatable {
    enum Direction: String { case outgoing, incoming }
    let peerFingerprint: String
    let gatewayURL: URL
    fileprivate let grant: APNSGateway.Envelope
    fileprivate let localRegistration: String?
    fileprivate var bilateral: Bool?
    // Old Mac registrations infer direction from explicit pairing grants.
    // A grant added in a live session must not change that inference.
    var learnedOnConnection: Bool?
    var usesBilateralPush: Bool { bilateral == true }

    /// Use the signed grant's destination, including legacy two-QR grants that bound both local tokens.
    var direction: Direction {
        get throws { try APNSGateway.direction(of: grant) }
    }

    /// Re-signing the same grant can produce a different signature. Keep an existing
    /// *valid* grant without rewriting the Keychain on every reconnect.
    @MainActor func matchesAuthorization(_ other: Self, from peerCode: String) -> Bool {
        guard peerFingerprint == other.peerFingerprint, gatewayURL == other.gatewayURL,
              localRegistration == other.localRegistration, bilateral == other.bilateral,
              grant.body == other.grant.body, let owner = try? PairingIdentity.pushVerifier(for: peerCode) else { return false }
        return (try? APNSGateway.verify(grant, purpose: .grant, with: owner)) != nil
    }

    func matchesLocal(token: String, environment: String) -> Bool {
        localRegistration == APNSGateway.registrationHash(token: token, environment: environment)
    }
}

struct APNSPairingResult {
    let peerCode: String
    let route: APNSRoute
    let replyQR: String?
}

enum APNSGateway {
    private static let productionURL = "https://jika-apns.hideden.dev"
    private static let developmentURL = "https://jika-apns-dev.hideden.dev"
    private static let legacyEndpoint = "https://jika-apns.jika-apns.workers.dev/push"

    static func serviceURL(for environment: String) throws -> String {
        switch environment {
        case "sandbox": return developmentURL
        case "production": return productionURL
        default: throw APNSGatewayError.invalidToken
        }
    }

    enum SignaturePurpose: String {
        case terminalAlert = "jika.terminal.alert.signature.v1."
        case terminalPreview = "jika.terminal.preview.signature.v1."
        case exchangeTicket = "jika.push.exchange-ticket.v1."
        case exchangeMac = "jika.push.exchange-mac.v1."
        case exchangePhone = "jika.push.exchange-phone.v1."
        case grant = "jika.push.grant.v1."
        case request = "jika.push.request.v1."
        case phone = "jika.push.phone.v1."
        case mac = "jika.push.mac.v1."
        case enrollmentHello = "jika.register.phone.v1."
        case enrollmentReply = "jika.register.mac.v1."
        case enrollmentConfirmation = "jika.register.confirmation.v1."

        func signedBytes(_ body: String) -> Data { Data((rawValue + body).utf8) }
    }

    struct Envelope: Codable, Equatable {
        let body: String
        let signature: String
    }

    private struct Grant: Codable {
        var owner: String?
        let sender: String
        let token: String?
        let topic: String
        let environment: String
        var purpose: String?
        var receiver: String?
        var macAlerts: Bool?
        var deliveryTopic: String?
        var subscription: String?
        var previewKey: String?
        var notificationActions: Bool?

        var app: App? { App(topic: topic, environment: environment, deliveryTopic: deliveryTopic) }
        var destinationTopic: String { deliveryTopic ?? topic }
    }

    private struct Request: Encodable {
        let grant: String
        let signal: String
        let expires: Int
        var presentation: String?
        var senderName: String?
        var kind: String?
        var session: String?
        var preview: String?
    }

    private struct PhoneQR: Codable {
        let key: String
        let token: String
        let environment: String
        let supportedProtocolVersions: [Int]?
        var topic: String?
    }

    private struct MacQR: Codable {
        let key: String
        let phoneRegistration: String
        let gatewayURL: URL
        let grant: Envelope
        let protocolVersion: Int?
    }

    private struct EnrollmentHello: Codable {
        let invitation: UUID
        let attempt: UUID
        let owner: String
        let phone: String
        var returnGrant: Envelope?
        var name: String?
        var supportedProtocolVersions: [Int]?
    }

    private struct EnrollmentReply: Codable {
        let invitation: UUID
        let attempt: UUID
        let owner: String
        let phone: String
        let grant: Envelope
        var bilateral: Bool?
        var name: String?
        var protocolVersion: Int?
    }

    private struct Response: Decodable {
        let accepted: Bool?
        let error: String?
    }

    private static let phonePrefix = "JIPA1P."
    private static let macPrefix = "JIPA1M."
    enum App: String, CaseIterable {
        case phone = "dev.hideden.jika-ios"
        case mac = "dev.hideden.jika-mac"

        var developmentTopic: String { rawValue + ".dev" }

        // Local issuance follows the installed bundle. Older sandbox builds used the release IDs.
        var localTopic: String {
            let id = Bundle.main.bundleIdentifier
            return Self.allCases.contains { $0.developmentTopic == id } ? developmentTopic : rawValue
        }

        // Existing clients verify the platform in "topic" and forward the entire signed envelope.
        // Only the issuing app can add the sandbox delivery override to that envelope.
        func deliveryOverride(for destination: String) -> String? {
            destination == developmentTopic ? destination : nil
        }

        init?(topic: String, environment: String, deliveryTopic: String? = nil) {
            guard environment == "sandbox" || environment == "production",
                  let app = Self.allCases.first(where: {
                      topic == $0.rawValue || (environment == "sandbox" && topic == $0.developmentTopic)
                  }) else { return nil }
            if let deliveryTopic {
                guard environment == "sandbox", topic == app.rawValue, deliveryTopic == app.developmentTopic else { return nil }
            }
            self = app
        }
    }

    static var phoneTopic: String { App.phone.localTopic }
    static var macTopic: String { App.mac.localTopic }
    private static let diagnosticsHeader = "X-JIKA-Diagnostics"
    private static let deliveryDiagnostics = "apns-delivery-v1"

    fileprivate static func direction(of envelope: Envelope) throws -> APNSRoute.Direction {
        let grant = try JSONDecoder().decode(Grant.self, from: decodeBase64URL(envelope.body))
        switch grant.app {
        case .mac where grant.purpose == nil && grant.token != nil: return .outgoing
        case .phone where grant.purpose == nil && grant.token != nil: return .incoming
        case .phone where grant.purpose == "answer" && grant.token == nil: return .incoming
        case .mac, .phone:
            if grant.purpose == "bilateral-answer", grant.token != nil { return .incoming }
            throw APNSGatewayError.invalidQR
        default: throw APNSGatewayError.invalidQR
        }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ string: String) throws -> Data {
        let clean = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = clean + String(repeating: "=", count: (4 - clean.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), base64URL(data) == string else {
            throw APNSGatewayError.invalidQR
        }
        return data
    }

    static func hexToken(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }

    static func validateRegistration(token: String, environment: String) throws {
        guard (2...512).contains(token.utf8.count), token.utf8.count.isMultiple(of: 2),
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              environment == "sandbox" || environment == "production" else { throw APNSGatewayError.invalidToken }
    }

    private static func registrationDigest(token: String, environment: String) -> SHA256.Digest {
        SHA256.hash(data: Data(("jika.push.registration.v1." + environment + "." + token).utf8))
    }

    fileprivate static func registrationHash(token: String, environment: String) -> String {
        base64URL(Data(registrationDigest(token: token, environment: environment)))
    }

    static func diagnosticDestinationID(token: String, environment: String) -> String? {
        guard (try? validateRegistration(token: token, environment: environment)) != nil else { return nil }
        return hexToken(Data(registrationDigest(token: token, environment: environment).prefix(8)))
    }

    // Identifies this signed request in the local log, including resends. Distinct from Apple's delivery ID.
    private static func diagnosticRequestID(_ request: URLRequest) -> String {
        hexToken(Data(SHA256.hash(data: request.httpBody ?? Data()).prefix(8)))
    }

    static func logPrepared(_ request: URLRequest, operation: String, destinationID: String?, topic: String,
                            environment: String, session: UUID? = nil) {
        guard let destinationID, App(topic: topic, environment: environment) != nil else { return }
        var line = "push.gateway.prepared operation=\(operation) requestID=\(diagnosticRequestID(request))"
        line += " destination=\(destinationID.uppercased()) topic=\(topic) environment=\(environment)"
        if let session { line += " session=\(session.uuidString)" }
        GuestDiagnostics.record(line)
    }

    @MainActor static func diagnosticDestinationID(for route: APNSRoute, identity: PairingIdentity) -> String? {
        guard let grant = verifiedOutgoingGrant(for: route, identity: identity), let token = grant.token else { return nil }
        return diagnosticDestinationID(token: token, environment: grant.environment)
    }

    @MainActor private static func verifiedOutgoingGrant(for route: APNSRoute, identity: PairingIdentity) -> Grant? {
        guard let owner = identity.registeredPushSigningKey(for: route.peerFingerprint),
              let grant = try? checkGrant(route, identity: identity, app: .mac),
              grant.owner == nil || grant.owner == owner,
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: decodeBase64URL(owner)),
              (try? verify(route.grant, purpose: .grant, with: verifier)) != nil,
              let token = grant.token, (try? validateRegistration(token: token, environment: grant.environment)) != nil
        else { return nil }
        return grant
    }

    static func endpointURL(_ input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 255,
              var url = URLComponents(string: value), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["", "/", "/push"].contains(url.percentEncodedPath)
        else { throw APNSGatewayError.invalidURL }
        url.path = "/push"
        guard let endpoint = url.url else { throw APNSGatewayError.invalidURL }
        return endpoint
    }

    // The legacy URL remains part of signed QR data. Translate it only for transport.
    static func transportEndpoint(_ gateway: URL, environment: String) throws -> URL {
        let endpoint = try endpointURL(gateway.absoluteString)
        guard isFirstParty(endpoint) else { throw APNSGatewayError.invalidURL }
        if endpoint.absoluteString == legacyEndpoint {
            return try endpointURL(serviceURL(for: environment))
        }
        return endpoint
    }

    private static func isServiceEndpoint(_ endpoint: URL) -> Bool {
        endpoint.absoluteString == productionURL + "/push" || endpoint.absoluteString == developmentURL + "/push"
    }

#if DEBUG
    /// Unit tests list their placeholder hosts here, so a fixture can never address a hosted gateway.
    /// Nothing in the app adds to it.
    static var testEndpoints: Set<String> = []
#endif

    /// An invitation or a saved route cannot direct signed requests to any other host.
    /// Earlier versions signed the legacy URL into QR data and routes that are still in use.
    static func isFirstParty(_ endpoint: URL) -> Bool {
#if DEBUG
        if testEndpoints.contains(endpoint.absoluteString) { return true }
#endif
        return isServiceEndpoint(endpoint) || endpoint.absoluteString == legacyEndpoint
    }

    @MainActor private static func signed<T: Encodable>(_ value: T, purpose: SignaturePurpose, identity: PairingIdentity) throws -> Envelope {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = base64URL(try encoder.encode(value))
        let signature = try identity.signPushBody(body, purpose: purpose)
        return Envelope(body: body, signature: base64URL(signature))
    }

    fileprivate static func verify(_ envelope: Envelope, purpose: SignaturePurpose,
                               with verifier: Curve25519.Signing.PublicKey) throws {
        let signature = try decodeBase64URL(envelope.signature)
        guard signature.count == 64, verifier.isValidSignature(signature, for: purpose.signedBytes(envelope.body)) else {
            throw APNSGatewayError.invalidQR
        }
    }

    private static func parseQR<T: Decodable>(_ code: String, prefix: String, as type: T.Type) throws -> (T, Envelope) {
        guard code.utf8.count <= 2_800, code.hasPrefix(prefix) else { throw APNSGatewayError.invalidQR }
        let fields = code.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[1].utf8.count == 86 else { throw APNSGatewayError.invalidQR }
        let envelope = Envelope(body: String(fields[0]), signature: String(fields[1]))
        guard let value = try? JSONDecoder().decode(type, from: decodeBase64URL(envelope.body)) else {
            throw APNSGatewayError.invalidQR
        }
        return (value, envelope)
    }

    @MainActor static func phoneQR(identity: PairingIdentity, token: String, environment: String, topic: String = phoneTopic) throws -> String {
        try validateRegistration(token: token, environment: environment)
        guard App(topic: topic, environment: environment) == .phone else { throw APNSGatewayError.invalidQR }
        let phone = PhoneQR(key: identity.pairingCode, token: token, environment: environment,
                            supportedProtocolVersions: JIKAProtocolVersion.supported, topic: topic)
        let qr = try signed(phone, purpose: .phone, identity: identity)
        return phonePrefix + qr.body + "." + qr.signature
    }

    @MainActor static func acceptPhoneQR(_ qr: String, identity: PairingIdentity, token: String,
                              environment: String, gatewayURL: String, topic: String = macTopic) throws -> APNSPairingResult {
        try validateRegistration(token: token, environment: environment)
        let endpoint = try endpointURL(gatewayURL)
        let (phone, registration) = try parseQR(qr, prefix: phonePrefix, as: PhoneQR.self)
        let phoneKey = try PairingIdentity.pushVerifier(for: phone.key)
        try verify(registration, purpose: .phone, with: phoneKey)
        let version = try JIKAProtocolVersion.negotiate(phone.supportedProtocolVersions)
        try validateRegistration(token: phone.token, environment: phone.environment)
        guard identity.pairingCode != phone.key else { throw APNSGatewayError.wrongDevice }

        let phoneDestination = phone.topic ?? App.phone.rawValue
        guard App(topic: phoneDestination, environment: phone.environment) == .phone,
              App(topic: topic, environment: environment) == .mac else { throw APNSGatewayError.invalidQR }

        // The owner authorizes one signing key and one APNs destination per direction.
        let toMac = Grant(owner: identity.apnsOwnerPublicKey, sender: base64URL(phoneKey.rawRepresentation),
                          token: token, topic: App.mac.rawValue, environment: environment,
                          deliveryTopic: App.mac.deliveryOverride(for: topic))
        let toPhone = Grant(sender: identity.apnsOwnerPublicKey, token: phone.token, topic: App.phone.rawValue,
                            environment: phone.environment, deliveryTopic: App.phone.deliveryOverride(for: phoneDestination))
        let mac = MacQR(key: identity.pairingCode,
                        phoneRegistration: registrationHash(token: phone.token, environment: phone.environment),
                        gatewayURL: endpoint, grant: try signed(toMac, purpose: .grant, identity: identity),
                        protocolVersion: version)
        let reply = try signed(mac, purpose: .mac, identity: identity)
        let route = APNSRoute(peerFingerprint: try PairingIdentity.fingerprint(forPairingCode: phone.key),
                              gatewayURL: endpoint, grant: try signed(toPhone, purpose: .grant, identity: identity),
                              localRegistration: registrationHash(token: token, environment: environment))
        return APNSPairingResult(peerCode: phone.key, route: route, replyQR: macPrefix + reply.body + "." + reply.signature)
    }

    @MainActor static func acceptMacQR(_ qr: String, identity: PairingIdentity, token: String, environment: String) throws -> APNSPairingResult {
        try validateRegistration(token: token, environment: environment)
        let (mac, response) = try parseQR(qr, prefix: macPrefix, as: MacQR.self)
        let macKey = try PairingIdentity.pushVerifier(for: mac.key)
        try verify(response, purpose: .mac, with: macKey)
        _ = try JIKAProtocolVersion.validateSelection(mac.protocolVersion, offered: JIKAProtocolVersion.supported)
        try verify(mac.grant, purpose: .grant, with: macKey)
        let local = registrationHash(token: token, environment: environment)
        guard let grant = try? JSONDecoder().decode(Grant.self, from: decodeBase64URL(mac.grant.body)),
              grant.owner == nil || grant.owner == base64URL(macKey.rawRepresentation),
              mac.phoneRegistration == local, grant.sender == identity.apnsOwnerPublicKey, grant.app == .mac else {
            throw APNSGatewayError.wrongDevice
        }
        guard let token = grant.token else { throw APNSGatewayError.invalidToken }
        try validateRegistration(token: token, environment: grant.environment)
        guard identity.pairingCode != mac.key else { throw APNSGatewayError.wrongDevice }
        let gateway = try endpointURL(mac.gatewayURL.absoluteString)
        guard isFirstParty(gateway) else { throw APNSGatewayError.invalidURL }
        let route = APNSRoute(peerFingerprint: try PairingIdentity.fingerprint(forPairingCode: mac.key),
                              gatewayURL: gateway, grant: mac.grant,
                              localRegistration: local)
        return APNSPairingResult(peerCode: mac.key, route: route, replyQR: nil)
    }

    @discardableResult @MainActor private static func checkGrant(_ route: APNSRoute, identity: PairingIdentity,
                                                                 app: App? = nil) throws -> Grant {
        guard identity.registeredPeerFingerprints.contains(route.peerFingerprint),
              let grant = try? JSONDecoder().decode(Grant.self, from: decodeBase64URL(route.grant.body)),
              let target = grant.app,
              grant.sender == identity.apnsOwnerPublicKey, app == nil || target == app else {
            throw APNSGatewayError.unpaired
        }
        if let purpose = grant.purpose {
            guard purpose == "answer", app == .phone, grant.token == nil,
                  let receiver = identity.registeredPushSigningKey(for: route.peerFingerprint),
                  grant.receiver == receiver else { throw APNSGatewayError.unpaired }
        }
        return grant
    }

    private static func encodeEnvelope(_ envelope: Envelope) throws -> String {
        String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
    }

    private static func readEnrollment<T: Decodable>(_ text: String, as type: T.Type) throws -> (T, Envelope) {
        guard text.utf8.count <= 6_144,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)),
              let body = try? decodeBase64URL(envelope.body),
              let value = try? JSONDecoder().decode(type, from: body) else { throw APNSGatewayError.invalidQR }
        return (value, envelope)
    }

    typealias LocalRegistration = (token: String, environment: String)

    /// A persistent, single-sender permission is separate from the short-lived
    /// invitation. A caller can authorize answers only, even when it is a Mac.
    @MainActor static func registrationGrant(identity: PairingIdentity, peerCode: String,
                                              local: KeyExchangeBridge.Registration, repliesOnly: Bool) throws -> Envelope {
        guard peerCode != identity.pairingCode, let target = App(topic: local.topic, environment: local.environment),
              repliesOnly || target == .mac else { throw APNSGatewayError.wrongDevice }
        try validateRegistration(token: local.token, environment: local.environment)
        let sender = try PairingIdentity.pushVerifier(for: peerCode)
        let grant = Grant(owner: identity.apnsOwnerPublicKey, sender: base64URL(sender.rawRepresentation),
                          token: local.token, topic: target.rawValue, environment: local.environment,
                          purpose: repliesOnly ? "bilateral-answer" : nil,
                          macAlerts: repliesOnly && target == .mac ? true : nil,
                          deliveryTopic: target.deliveryOverride(for: local.topic))
        return try signed(grant, purpose: .grant, identity: identity)
    }

    /// Additional setup on the authenticated, reliable WebRTC channel. Only ciphertext
    /// crosses the WebKit bridge. Each direction is bound to this offer and this token exchange.
    struct ConnectedSetup {
        let offer: UUID
        let challenge: UUID
        let request: UUID

        private func context(repliesOnly: Bool) -> Data {
            let kind = repliesOnly ? "answer" : "offer"
            return Data("jika.push.connected.v1.\(offer).\(challenge).\(request).\(kind)".utf8)
        }

        @MainActor func seal(by identity: PairingIdentity, to peer: String, local: KeyExchangeBridge.Registration,
                             repliesOnly: Bool) throws -> String {
            let grant = try registrationGrant(identity: identity, peerCode: peer, local: local, repliesOnly: repliesOnly)
            return try identity.sealEnrollment(encodeEnvelope(grant), to: peer, context: context(repliesOnly: repliesOnly))
        }

        @MainActor func open(_ ciphertext: String, by identity: PairingIdentity, from peer: String,
                             local: KeyExchangeBridge.Registration, hosting: Bool) throws -> APNSRoute {
            guard peer != identity.pairingCode, let app = App(topic: local.topic, environment: local.environment),
                  !hosting || app == .mac else { throw APNSGatewayError.wrongDevice }
            try validateRegistration(token: local.token, environment: local.environment)
            let text = try identity.openEnrollment(ciphertext, context: context(repliesOnly: hosting))
            let grant = try JSONDecoder().decode(Envelope.self, from: Data(text.utf8))
            guard grant.body.utf8.count <= 1536, grant.signature.utf8.count == 86 else { throw APNSGatewayError.invalidQR }
            let signer = try PairingIdentity.pushVerifier(for: peer)
            let destination: Grant
            if hosting {
                destination = try validateReturnGrant(grant, sender: identity.apnsOwnerPublicKey, owner: signer)
            } else {
                destination = try validateHostGrant(grant, sender: identity.apnsOwnerPublicKey, owner: signer)
            }
            // The peer cannot supply a gateway URL. Follow the signed destination environment.
            return try APNSRoute(peerFingerprint: PairingIdentity.fingerprint(forPairingCode: peer),
                                 gatewayURL: endpointURL(serviceURL(for: destination.environment)), grant: grant,
                                 localRegistration: registrationHash(token: local.token, environment: local.environment),
                                 bilateral: true)
        }
    }

    private static func validateHostGrant(_ envelope: Envelope, sender: String, owner: Curve25519.Signing.PublicKey) throws -> Grant {
        try verify(envelope, purpose: .grant, with: owner)
        let grant = try JSONDecoder().decode(Grant.self, from: decodeBase64URL(envelope.body))
        guard grant.owner == base64URL(owner.rawRepresentation), grant.sender == sender, grant.app == .mac,
              grant.purpose == nil, let token = grant.token else { throw APNSGatewayError.wrongDevice }
        try validateRegistration(token: token, environment: grant.environment)
        return grant
    }

    /// The outer handshake signs each grant together with the approved attempt.
    /// Independently verify the inner signature, purpose, peer and destination.
    @MainActor static func handshakeRoute(grant: Envelope, identity: PairingIdentity, peerCode: String,
                                          invitation: KeyExchangeInvite, local: KeyExchangeBridge.Registration,
                                          hosting: Bool) throws -> APNSRoute {
        guard peerCode != identity.pairingCode, invitation.mode == .registration, invitation.expires > .now,
              invitation.ownerCode == (hosting ? identity.pairingCode : peerCode),
              grant.body.utf8.count <= 1536, grant.signature.utf8.count == 86 else { throw APNSGatewayError.invalidQR }
        try validateRegistration(token: local.token, environment: local.environment)
        let signer = try PairingIdentity.pushVerifier(for: peerCode)
        if hosting {
            guard invitation.matchesRegistration((local.token, local.environment)), invitation.topic == local.topic else {
                throw APNSGatewayError.wrongDevice
            }
            _ = try validateReturnGrant(grant, sender: identity.apnsOwnerPublicKey, owner: signer)
        } else {
            let destination = try validateHostGrant(grant, sender: identity.apnsOwnerPublicKey, owner: signer)
            guard destination.destinationTopic == invitation.topic,
                  let token = destination.token, invitation.matchesRegistration((token, destination.environment)) else {
                throw APNSGatewayError.wrongDevice
            }
        }
        return try APNSRoute(peerFingerprint: PairingIdentity.fingerprint(forPairingCode: peerCode),
                             gatewayURL: invitation.gatewayURL, grant: grant,
                             localRegistration: registrationHash(token: local.token, environment: local.environment), bilateral: true)
    }

    @MainActor static func enrollmentHello(identity: PairingIdentity, invite: KeyExchangeInvite,
                                           attempt: UUID, local: LocalRegistration? = nil, topic: String = phoneTopic) throws -> String {
        guard invite.mode == .registration, invite.expires > .now, identity.pairingCode != invite.ownerCode else {
            throw APNSGatewayError.invalidQR
        }
        var hello = EnrollmentHello(invitation: invite.id, attempt: attempt, owner: invite.ownerCode,
                                    phone: identity.pairingCode, supportedProtocolVersions: JIKAProtocolVersion.supported)
        if let local {
            guard invite.supportsDirectChannel || invite.supportsBilateralPush else { throw APNSGatewayError.invalidQR }
            hello.returnGrant = try registrationGrant(identity: identity, peerCode: invite.ownerCode,
                local: (local.token, local.environment, topic), repliesOnly: true)
            hello.name = DeviceDisplayName.current
        }
        return try encodeEnvelope(signed(hello, purpose: .enrollmentHello, identity: identity))
    }

    @MainActor static func enrollmentRequester(in text: String, identity: PairingIdentity,
                                               invite: KeyExchangeInvite, attempt: UUID) throws -> String {
        try verifiedEnrollmentHello(text, identity: identity, invite: invite, attempt: attempt).hello.phone
    }

    @MainActor private static func verifiedEnrollmentHello(_ text: String, identity: PairingIdentity,
                                                            invite: KeyExchangeInvite, attempt: UUID)
        throws -> (hello: EnrollmentHello, version: Int) {
        let (hello, proof) = try readEnrollment(text, as: EnrollmentHello.self)
        guard invite.mode == .registration, invite.expires > .now, hello.invitation == invite.id,
              hello.attempt == attempt, hello.owner == identity.pairingCode, invite.ownerCode == hello.owner,
              hello.phone != hello.owner else { throw APNSGatewayError.wrongDevice }
        let phoneSigner = try PairingIdentity.pushVerifier(for: hello.phone)
        try verify(proof, purpose: .enrollmentHello, with: phoneSigner)
        return (hello, try JIKAProtocolVersion.negotiate(hello.supportedProtocolVersions))
    }

    @MainActor static func enrollmentReply(to text: String, identity: PairingIdentity, invite: KeyExchangeInvite,
                                           attempt: UUID, macToken: String, environment: String, bilateral: Bool = false)
        throws -> (route: APNSRoute, peerCode: String, message: String, name: String?) {
        let (hello, version) = try verifiedEnrollmentHello(text, identity: identity, invite: invite, attempt: attempt)
        let requester = hello.phone
        let phoneSigner = try PairingIdentity.pushVerifier(for: requester)
        try validateRegistration(token: macToken, environment: environment)
        guard invite.environment == environment else { throw APNSGatewayError.wrongDevice }
        let phoneSigningKey = base64URL(phoneSigner.rawRepresentation)
        let destination = try registrationGrant(identity: identity, peerCode: requester,
            local: (macToken, environment, invite.topic), repliesOnly: false)
        let reply = EnrollmentReply(invitation: invite.id, attempt: attempt, owner: identity.pairingCode, phone: requester,
                                    grant: destination,
                                    bilateral: bilateral ? true : nil, name: bilateral ? DeviceDisplayName.current : nil,
                                    protocolVersion: version)
        let responseOnly: Envelope
        if bilateral {
            guard invite.supportsDirectChannel || invite.supportsBilateralPush,
                  let returnGrant = hello.returnGrant else { throw APNSGatewayError.invalidQR }
            _ = try validateReturnGrant(returnGrant, sender: identity.apnsOwnerPublicKey, owner: phoneSigner)
            responseOnly = returnGrant
        } else {
            guard hello.returnGrant == nil else { throw APNSGatewayError.invalidQR }
            responseOnly = try answerGrant(identity: identity, receiver: phoneSigningKey, environment: environment)
        }
        let route = APNSRoute(peerFingerprint: try PairingIdentity.fingerprint(forPairingCode: requester),
                              gatewayURL: invite.gatewayURL, grant: responseOnly,
                              localRegistration: registrationHash(token: macToken, environment: environment),
                              bilateral: bilateral ? true : nil)
        return (route, requester, try encodeEnvelope(signed(reply, purpose: .enrollmentReply, identity: identity)),
                hello.name.flatMap(DeviceDisplayName.normalized))
    }

    @MainActor private static func answerGrant(identity: PairingIdentity, receiver: String, environment: String) throws -> Envelope {
        let grant = Grant(owner: identity.apnsOwnerPublicKey, sender: identity.apnsOwnerPublicKey, token: nil, topic: App.phone.rawValue,
                          environment: environment, purpose: "answer", receiver: receiver)
        return try signed(grant, purpose: .grant, identity: identity)
    }

    @MainActor static func registeredRoute(from text: String, identity: PairingIdentity, invite: KeyExchangeInvite,
                                           attempt: UUID, local: LocalRegistration? = nil) throws -> APNSRoute {
        try registeredPeer(from: text, identity: identity, invite: invite, attempt: attempt, local: local).route
    }

    @MainActor static func registeredPeer(from text: String, identity: PairingIdentity, invite: KeyExchangeInvite,
                                          attempt: UUID, local: LocalRegistration?) throws -> (route: APNSRoute, name: String?) {
        let (reply, proof) = try readEnrollment(text, as: EnrollmentReply.self)
        guard invite.mode == .registration, invite.expires > .now, reply.invitation == invite.id,
              reply.attempt == attempt, reply.owner == invite.ownerCode, reply.phone == identity.pairingCode,
              reply.phone != reply.owner, (reply.bilateral == true) == (local != nil) else { throw APNSGatewayError.wrongDevice }
        let verifier = try PairingIdentity.pushVerifier(for: invite.ownerCode)
        try verify(proof, purpose: .enrollmentReply, with: verifier)
        try invite.validateReplyVersion(reply.protocolVersion)
        try verify(reply.grant, purpose: .grant, with: verifier)
        let grant = try JSONDecoder().decode(Grant.self, from: decodeBase64URL(reply.grant.body))
        guard grant.owner == nil || grant.owner == base64URL(verifier.rawRepresentation),
              grant.app == .mac, grant.destinationTopic == invite.topic, grant.environment == invite.environment,
              grant.sender == identity.apnsOwnerPublicKey,
              grant.purpose == nil, let token = grant.token else { throw APNSGatewayError.invalidQR }
        try validateRegistration(token: token, environment: grant.environment)
        if let local { try validateRegistration(token: local.token, environment: local.environment) }
        let route = APNSRoute(peerFingerprint: try PairingIdentity.fingerprint(forPairingCode: invite.ownerCode),
                         gatewayURL: invite.gatewayURL, grant: reply.grant,
                         localRegistration: local.map { registrationHash(token: $0.token, environment: $0.environment) },
                         bilateral: reply.bilateral)
        return (route, reply.name.flatMap(DeviceDisplayName.normalized))
    }

    private static func validateReturnGrant(_ envelope: Envelope, sender: String, owner: Curve25519.Signing.PublicKey) throws -> Grant {
        try verify(envelope, purpose: .grant, with: owner)
        let grant = try JSONDecoder().decode(Grant.self, from: decodeBase64URL(envelope.body))
        guard grant.owner == base64URL(owner.rawRepresentation), grant.sender == sender, grant.app != nil,
              grant.purpose == "bilateral-answer", let token = grant.token else { throw APNSGatewayError.invalidQR }
        try validateRegistration(token: token, environment: grant.environment)
        return grant
    }

    @MainActor static func bilateralReplyRequest(_ signal: String, session: UUID, expires: Date, route: APNSRoute,
                                                 identity: PairingIdentity, enrollmentPeer: String? = nil) throws -> URLRequest {
        guard route.usesBilateralPush else { throw APNSGatewayError.unpaired }
        let owner: Curve25519.Signing.PublicKey
        if let enrollmentPeer {
            guard try PairingIdentity.fingerprint(forPairingCode: enrollmentPeer) == route.peerFingerprint else {
                throw APNSGatewayError.wrongDevice
            }
            owner = try PairingIdentity.pushVerifier(for: enrollmentPeer)
        } else {
            guard let signer = identity.registeredPushSigningKey(for: route.peerFingerprint) else { throw APNSGatewayError.unpaired }
            owner = try Curve25519.Signing.PublicKey(rawRepresentation: decodeBase64URL(signer))
        }
        let grant = try validateReturnGrant(route.grant, sender: identity.apnsOwnerPublicKey, owner: owner)
        let kind = enrollmentPeer == nil ? "answer" : "enrollment-reply"
        let id = session.uuidString.lowercased()
        let payload: [String: Any] = ["aps": ["content-available": 1], "kind": kind, "session": id, "s": signal]
        guard signal.utf8.count <= 4096,
              try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]).count <= 4096 else {
            throw APNSGatewayError.tooLarge
        }
        if enrollmentPeer == nil { try validateSignal(signal) } else { _ = try decodeBase64URL(signal) }
        let message = Request(grant: route.grant.signature, signal: signal, expires: try expirySeconds(expires, now: .now),
                              presentation: grant.app == .mac ? "mac-reply-alert-v1" : nil, kind: kind, session: id)
        var endpoint = try transportEndpoint(route.gatewayURL, environment: grant.environment)
        if isServiceEndpoint(endpoint) { endpoint = try endpointURL(serviceURL(for: grant.environment)) }
        var http = try post(to: endpoint, grant: route.grant, request: signed(message, purpose: .request, identity: identity))
        #if DEBUG
        if grant.environment == "sandbox" { requestDeliveryID(in: &http) }
        #endif
        logPrepared(http, operation: kind, destinationID: grant.token.flatMap { diagnosticDestinationID(token: $0, environment: grant.environment) },
                    topic: grant.destinationTopic, environment: grant.environment, session: session)
        return http
    }

    @MainActor static func sendBilateralAnswer(_ signal: String, session: UUID, expires: Date, route: APNSRoute,
                                               identity: PairingIdentity) async throws {
        try await sendRequest(bilateralReplyRequest(signal, session: session, expires: expires, route: route, identity: identity))
    }

    private static func expirySeconds(_ expires: Date, now: Date) throws -> Int {
        guard expires.timeIntervalSince(now) <= 330,
              let expiry = Int(exactly: expires.timeIntervalSince1970.rounded(.down)),
              Double(expiry) > now.timeIntervalSince1970 else { throw APNSGatewayError.expired }
        return expiry
    }

    static func validateSignal(_ signal: String) throws {
        guard signal.hasPrefix("PLS1."), let ciphertext = Data(base64Encoded: String(signal.dropFirst(5))),
              ciphertext.count > 112, ciphertext.base64EncodedString() == String(signal.dropFirst(5))
        else { throw APNSGatewayError.invalidSignal }
    }

    @MainActor static func pushRequest(_ signal: String, expires: Date, route: APNSRoute,
                                       identity: PairingIdentity, now: Date = .now) throws -> URLRequest {
        let grant = try checkGrant(route, identity: identity)
        let expiry = try expirySeconds(expires, now: now)
        var request = Request(grant: route.grant.signature, signal: signal, expires: expiry)
        // The gateway may omit the optional alert to fit APNs' payload limit. PLS1 is ASCII base64.
        let payloadOverhead = #"{"aps":{"content-available":1},"s":""}"#.utf8.count
        if verifiedOutgoingGrant(for: route, identity: identity) != nil {
            request.presentation = "connection-alert-v1"
            request.senderName = DeviceDisplayName.current
        }
        guard signal.utf8.count + payloadOverhead <= 4096 else { throw APNSGatewayError.tooLarge }
        try validateSignal(signal)
        let envelope = try signed(request, purpose: .request, identity: identity)
        var endpoint = try transportEndpoint(route.gatewayURL, environment: grant.environment)
        // Select the hosted gateway for the signed destination, including mixed-build pairs.
        if isServiceEndpoint(endpoint) {
            endpoint = try endpointURL(serviceURL(for: grant.environment))
        }
        var http = try post(to: endpoint, grant: route.grant, request: envelope)
#if DEBUG
        if grant.environment == "sandbox", request.presentation != nil {
            requestDeliveryID(in: &http)
        }
#endif
        logPrepared(http, operation: "offer", destinationID: grant.token.flatMap { diagnosticDestinationID(token: $0, environment: grant.environment) },
                    topic: grant.destinationTopic, environment: grant.environment)
        return http
    }

    private static func post(to url: URL, grant: Envelope, request: Envelope) throws -> URLRequest {
        var http = URLRequest(url: url)
        http.httpMethod = "POST"
        http.timeoutInterval = 30
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.httpBody = try JSONEncoder().encode(["grant": grant, "request": request])
        return http
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
    }()

    @MainActor static func send(_ signal: String, expires: Date, route: APNSRoute, identity: PairingIdentity) async throws {
        _ = try await sendReportingDelivery(signal, expires: expires, route: route, identity: identity)
    }

    @MainActor static func sendReportingDelivery(_ signal: String, expires: Date, route: APNSRoute,
                                                 identity: PairingIdentity) async throws -> String? {
        let request = try pushRequest(signal, expires: expires, route: route, identity: identity)
        let response = try await sendRequest(request)
#if DEBUG
        if request.value(forHTTPHeaderField: diagnosticsHeader) == deliveryDiagnostics {
            let presentation = response.value(forHTTPHeaderField: "X-JIKA-APNS-Presentation")
            GuestDiagnostics.record(presentation == "alert-10" ? "push.offer.presentation alert-10" : "push.offer.presentation unconfirmed")
        }
#endif
        return deliveryID(from: response, for: request)
    }

#if DEBUG
    static func requestDeliveryID(in request: inout URLRequest) {
        request.setValue(deliveryDiagnostics, forHTTPHeaderField: diagnosticsHeader)
    }
#endif

    static func deliveryID(from response: HTTPURLResponse, for request: URLRequest) -> String? {
        guard request.value(forHTTPHeaderField: diagnosticsHeader) == deliveryDiagnostics,
              let id = response.value(forHTTPHeaderField: "apns-unique-id"),
              !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return id
    }

    @discardableResult static func sendRequest(_ request: URLRequest, using session: URLSession = APNSGateway.session) async throws -> HTTPURLResponse {
        let requestID = diagnosticRequestID(request)
        do {
            let response = try await acceptedResponse(for: request, using: session)
            var line = "push.gateway.accepted requestID=\(requestID) http=\(response.statusCode)"
            if let id = response.value(forHTTPHeaderField: "apns-id").flatMap(UUID.init(uuidString:)) {
                line += " apnsID=\(id.uuidString)"
            }
            if let id = deliveryID(from: response, for: request) { line += " deliveryID=\(id)" }
            DebugLogStore.shared.record(line)
            return response
        } catch {
            let status: String
            switch error {
            case APNSGatewayError.gateway(let code, let reason):
                // Only export known categories. A custom gateway can return arbitrary error text.
                switch reason {
                case "BadDeviceToken", "DeviceTokenNotForTopic", "Unregistered", "InvalidProviderToken",
                     "ExpiredProviderToken", "TooManyRequests", "APNsRejected", "APNsUnreachable", "GatewayConfiguration":
                    status = "http=\(code) reason=\(reason ?? "")"
                default: status = "http=\(code)"
                }
            case let error as URLError: status = "urlError=\(error.errorCode)"
            default: status = "invalid-response"
            }
            GuestDiagnostics.record("push.gateway.failed requestID=\(requestID) \(status)")
            throw error
        }
    }

    private static func acceptedResponse(for request: URLRequest, using session: URLSession) async throws -> HTTPURLResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw APNSGatewayError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 512 else {
                bytes.task.cancel()
                // Cloudflare can return a full HTML page for an edge rate limit.
                if http.statusCode == 429 { throw APNSGatewayError.gateway(429, nil) }
                throw APNSGatewayError.invalidResponse
            }
            data.append(byte)
        }
        let body = try? JSONDecoder().decode(Response.self, from: data)
        guard http.statusCode == 200 else {
            let reason = body?.error.flatMap { code in
                code.utf8.count <= 48 && code.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) || $0 == 95
                } ? code : nil
            }
            throw APNSGatewayError.gateway(http.statusCode, reason)
        }
        guard body?.accepted == true else { throw APNSGatewayError.invalidResponse }
        return http
    }
}

struct APNSRouteStore {
    private let service: String
    init(service: String = (Bundle.main.bundleIdentifier ?? "dev.hideden.jika") + ".apnsRoutes.v1") {
        self.service = service
    }

    private func query(_ fingerprint: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: fingerprint, kSecUseDataProtectionKeychain as String: true]
    }

    private func read(account: String, fingerprint: String) throws -> APNSRoute? {
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw APNSGatewayError.keychain(status) }
        let route = try JSONDecoder().decode(APNSRoute.self, from: data)
        guard route.peerFingerprint == fingerprint else { throw APNSGatewayError.invalidQR }
        return route
    }

    func route(for fingerprint: String, direction: APNSRoute.Direction) throws -> APNSRoute? {
        if let route = try read(account: fingerprint + "." + direction.rawValue, fingerprint: fingerprint) {
            guard try route.direction == direction else { throw APNSGatewayError.invalidQR }
            return route
        }
        guard let legacy = try read(account: fingerprint, fingerprint: fingerprint),
              try legacy.direction == direction else { return nil }
        return legacy
    }

    func save(_ route: APNSRoute) throws {
        let item = try query(route.peerFingerprint + "." + route.direction.rawValue)
        let data = try JSONEncoder().encode(route)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let newItem = item.merging(attributes) { _, value in value }
        var status = SecItemAdd(newItem as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw APNSGatewayError.keychain(status) }
    }

    private func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw APNSGatewayError.keychain(status) }
    }

    func remove(for fingerprint: String, direction: APNSRoute.Direction) throws {
        if let legacy = try read(account: fingerprint, fingerprint: fingerprint), try legacy.direction == direction {
            try delete(account: fingerprint)
        }
        try delete(account: fingerprint + "." + direction.rawValue)
    }

    func remove(for fingerprint: String) throws {
        try delete(account: fingerprint)
        try delete(account: fingerprint + "." + APNSRoute.Direction.outgoing.rawValue)
        try delete(account: fingerprint + "." + APNSRoute.Direction.incoming.rawValue)
    }
}

// Only the registered iPhone can issue this separate, opt-in grant. A
// connection-reply grant never authorizes a terminal banner or vice versa.
extension APNSGateway {
    struct TerminalAlert: Codable, Equatable, Identifiable {
        let id: UUID
        let sender: String
        let subscription: UUID
        let tab: UUID?
        let status: TerminalProgramStatus
        var message: String? = nil
        var action: NotificationDestination? = nil

        var kind: String { action != nil ? "terminal-notice" : "terminal-" + status.rawValue }
    }

    @MainActor static func terminalGrant(identity: PairingIdentity, mac: String, local: LocalRegistration,
                                         subscription: UUID, topic: String = phoneTopic,
                                         previewKey: Data? = nil, notificationActions: Bool = false) throws -> Envelope {
        if let previewKey, previewKey.count != 32 { throw APNSGatewayError.invalidSignal }
        guard let sender = identity.registeredPushSigningKey(for: mac),
              App(topic: topic, environment: local.environment) == .phone else { throw APNSGatewayError.unpaired }
        try validateRegistration(token: local.token, environment: local.environment)
        let grant = Grant(owner: identity.apnsOwnerPublicKey, sender: sender, token: local.token,
                          topic: App.phone.rawValue, environment: local.environment, purpose: "terminal-alert",
                          deliveryTopic: App.phone.deliveryOverride(for: topic), subscription: subscription.uuidString.lowercased(),
                          previewKey: previewKey.map(base64URL), notificationActions: notificationActions ? true : nil)
        return try signed(grant, purpose: .grant, identity: identity)
    }

    @MainActor static func terminalSubscription(_ proof: Envelope, identity: PairingIdentity,
                                                phone: String) throws -> UUID {
        try checkedTerminalGrant(proof, identity: identity, phone: phone).subscription
    }

    @MainActor static func notificationCapabilities(_ proof: Envelope, identity: PairingIdentity, phone: String) throws
        -> (preview: Bool, actions: Bool) {
        let grant = try checkedTerminalGrant(proof, identity: identity, phone: phone).grant
        return (grant.previewKey != nil, grant.notificationActions == true)
    }

    @MainActor private static func checkedTerminalGrant(_ proof: Envelope, identity: PairingIdentity,
                                                        phone: String) throws -> (grant: Grant, subscription: UUID) {
        guard let key = identity.registeredPushSigningKey(for: phone) else { throw APNSGatewayError.unpaired }
        try verify(proof, purpose: .grant, with: Curve25519.Signing.PublicKey(rawRepresentation: decodeBase64URL(key)))
        let grant = try JSONDecoder().decode(Grant.self, from: decodeBase64URL(proof.body))
        guard grant.owner == key, grant.sender == identity.apnsOwnerPublicKey, grant.app == .phone,
              grant.purpose == "terminal-alert", let token = grant.token,
              let value = grant.subscription, let subscription = UUID(uuidString: value) else {
            throw APNSGatewayError.wrongDevice
        }
        try validateRegistration(token: token, environment: grant.environment)
        if let preview = grant.previewKey, try decodeBase64URL(preview).count != 32 {
            throw APNSGatewayError.invalidSignal
        }
        return (grant, subscription)
    }

    @MainActor static func terminalAlertRequest(tab: UUID?, status: TerminalProgramStatus, phone: String,
                                                grant proof: Envelope, identity: PairingIdentity,
                                                message: String? = nil, action: NotificationDestination? = nil) throws -> URLRequest {
        guard TerminalNotice.isValid(tab: tab, action: action, status: status, message: message) else {
            throw APNSGatewayError.invalidSignal
        }
        let (grant, subscription) = try checkedTerminalGrant(proof, identity: identity, phone: phone)
        guard action == nil || grant.notificationActions == true else { throw APNSGatewayError.wrongDevice }
        let notice = TerminalAlert(id: UUID(), sender: identity.fingerprint, subscription: subscription,
                                   tab: tab, status: status, message: message, action: action)
        let signature = try signed(notice, purpose: .terminalAlert, identity: identity)
        let signal = try identity.sealTerminalAlert(encodeEnvelope(signature), to: phone)
        guard signal.utf8.count <= 3000 else { throw APNSGatewayError.invalidSignal }
        var request = Request(grant: proof.signature, signal: signal, expires: Int(Date().timeIntervalSince1970) + 300,
                              kind: notice.kind)
        if let previewText = message ?? action?.defaultMessage, let key = grant.previewKey {
            let preview = try TerminalNotificationPreview.seal(message: previewText, expires: request.expires, signal: signal,
                                                               subscription: subscription, publicKey: decodeBase64URL(key),
                                                               template: message == nil ? action?.template : nil) {
                try identity.signPushBody($0, purpose: .terminalPreview)
            }
            // Leave room for the fixed APNs alert, including title, category, sound and flags.
            guard preview.utf8.count <= 1400, preview.utf8.count + signal.utf8.count <= 3800 else {
                throw APNSGatewayError.invalidSignal
            }
            request.preview = preview
        }
        let url = try endpointURL(serviceURL(for: grant.environment))
        return try post(to: url, grant: proof, request: signed(request, purpose: .request, identity: identity))
    }

    @MainActor static func readTerminalAlert(signal: String, kind: String,
                                             identity: PairingIdentity) throws -> TerminalAlert {
        let (notice, signature) = try readEnrollment(identity.openTerminalAlert(signal), as: TerminalAlert.self)
        guard let key = identity.registeredPushSigningKey(for: notice.sender),
              notice.kind == kind, TerminalNotice.isValid(tab: notice.tab, action: notice.action,
                                                          status: notice.status, message: notice.message) else {
            throw APNSGatewayError.invalidSignal
        }
        try verify(signature, purpose: .terminalAlert, with: Curve25519.Signing.PublicKey(rawRepresentation: decodeBase64URL(key)))
        return notice
    }
}
