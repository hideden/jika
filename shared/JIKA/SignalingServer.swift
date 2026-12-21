import CryptoKit
import Foundation

enum SignalingProblem: LocalizedError, Equatable {
    case address, environment, card, pass, unavailable, access, offline, timeout, limit, replaced, invalidResponse

    var errorDescription: String? {
        switch self {
        case .address: L("signal.error.address")
        case .environment: L("signal.error.environment")
        case .card: L("signal.error.card")
        case .pass: L("signal.error.pass")
        case .unavailable: L("signal.error.unavailable")
        case .access: L("signal.error.access")
        case .offline: L("signal.error.offline")
        case .timeout: L("signal.error.timeout")
        case .limit: L("signal.error.limit")
        case .replaced: L("signal.error.replaced")
        case .invalidResponse: L("signal.error.reply")
        }
    }

    /// A missing listener (4004) is indistinguishable from a key outside that
    /// listener's list. Apple routes must authorize this peer independently.
    var allowsFallbackBeforeReceipt: Bool {
        switch self {
        case .unavailable, .timeout, .offline, .limit: true
        case .address, .environment, .card, .pass, .access, .replaced, .invalidResponse: false
        }
    }

    static func transport(_ error: Error) -> SignalingProblem {
        if let known = error as? Self { return known }
        if error is DecodingError { return .invalidResponse }
        if let url = error as? URLError {
            switch url.code {
            case .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
                 .secureConnectionFailed, .userAuthenticationRequired: return .access
            default: break
            }
        }
        switch error as? SignalSocket.Failure {
        case .endpoint: return .address
        case .frame: return .invalidResponse
        case .denied: return .access
        case .expired: return .timeout
        case .limited: return .limit
        case .offline: return .offline
        case .replaced: return .replaced
        case nil: return (error as? URLError)?.code == .timedOut ? .timeout : .unavailable
        }
    }
}

enum SignalingServer {
    static let productionHost = "jika-signal.hideden.dev"
    static let developmentHost = "jika-signal-dev.hideden.dev"
    #if DEBUG
    static let officialHost = developmentHost
    static let environment = "development"
    #else
    static let officialHost = productionHost
    static let environment = "production"
    #endif
    static let official = URL(string: "wss://\(officialHost)/v1/signal")!

    // Ordinary unit tests exercise the real route selection but must never
    // contact public services. The two-process integration run opts in to dev.
    static func checkTestNetwork(_ endpoint: URL) throws {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["JIKA_UNIT_TEST_HOST"] == "1", endpoint.scheme != "ws",
           !(endpoint == official && env["JIKA_TEST_SIGNALING_SERVICE"] == "development") {
            throw SignalingProblem.unavailable
        }
        #endif
    }

    // Accept a bare DNS name or the full endpoint. Never follow a profile to
    // another path, staging service, embedded credential, or insecure endpoint.
    static func endpoint(_ input: String) throws -> URL {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 512,
              !text.contains(where: { $0.isWhitespace || $0.isNewline }),
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "\\@%?#")) == nil else {
            throw SignalingProblem.address
        }
        if !text.contains("://") { text = "wss://" + text }
        guard let authority = text.range(of: "://")?.upperBound,
              text[authority...].prefix(while: { $0 != "/" }).last != ":",
              var components = URLComponents(string: text), let rawHost = components.url?.host,
              !rawHost.isEmpty, let scheme = components.scheme?.lowercased(),
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, ["", "/", "/v1/signal"].contains(components.path),
              components.port.map({ (1...65535).contains($0) }) ?? true else { throw SignalingProblem.address }
        let host = rawHost.lowercased()
        switch scheme {
        case "wss", "https":
            components.scheme = "wss"
            if components.port == 443 { components.port = nil }
        #if DEBUG
        case "ws" where host == "127.0.0.1" && ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1":
            components.scheme = "ws"
            if components.port == 80 { components.port = nil }
        #endif
        default: throw SignalingProblem.address
        }
        guard host.utf8.count <= 253,
              !host.hasSuffix("."), !host.contains(".."), !host.hasPrefix("."),
              (host.hasPrefix("[") && host.hasSuffix("]")) || host.split(separator: ".").allSatisfy({
                  $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
                      $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { throw SignalingProblem.address }
        components.host = host
        components.path = "/v1/signal"
        guard let url = components.url, url.host == host else { throw SignalingProblem.address }
        if host == productionHost || host == developmentHost {
            guard url == official else { throw SignalingProblem.environment }
        }
        guard host != "jika-apns.hideden.dev", host != "jika-apns-dev.hideden.dev" else { throw SignalingProblem.address }
        return url
    }

    static func validatedPass(_ value: String?, for endpoint: URL) throws -> String? {
        guard let token = value?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else { return nil }
        guard endpoint != official, token.utf8.count == 97,
              token.range(of: #"^[0-9]{10}\.[A-Za-z0-9_-]{86}$"#, options: .regularExpression) != nil,
              let expiry = TimeInterval(token.prefix(10)), expiry > Date().timeIntervalSince1970 else {
            throw SignalingProblem.pass
        }
        return token
    }
}

/// Only the paired recipient validates this signed setup card. The server sees
/// the room and room's admission signature, never the device ID or its signature.
struct SignalingCard: Codable, Equatable {
    let environment: String
    let endpoint: URL
    let fingerprint: String
    let room: String
    let invite: String

    private static func invitation(_ endpoint: URL, room: String) -> Data {
        Data(["jika.signal.invitation.v1", endpoint.absoluteString, room].joined(separator: "\n").utf8)
    }

    @MainActor
    init(identity: PairingIdentity, endpoint: URL, key: Curve25519.Signing.PrivateKey) throws {
        try self.init(fingerprint: identity.fingerprint, endpoint: endpoint, key: key)
    }

    @MainActor
    init(fingerprint: String, endpoint: URL, key: Curve25519.Signing.PrivateKey) throws {
        guard try SignalingServer.endpoint(endpoint.absoluteString) == endpoint else { throw SignalingProblem.address }
        self.environment = SignalingServer.environment
        self.endpoint = endpoint
        self.fingerprint = fingerprint
        self.room = SignalSocket.encode(key.publicKey.rawRepresentation)
        self.invite = try SignalSocket.encode(key.signature(for: Self.invitation(endpoint, room: room)))
    }

    @MainActor
    func validate() throws {
        guard environment == SignalingServer.environment else { throw SignalingProblem.environment }
        guard try SignalingServer.endpoint(endpoint.absoluteString) == endpoint else { throw SignalingProblem.address }
        guard SignalSocket.isKey(room), let raw = try? APNSGateway.decodeBase64URL(room),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let proof = try? APNSGateway.decodeBase64URL(invite), proof.count == 64,
              SignalSocket.encode(proof) == invite,
              key.isValidSignature(proof, for: Self.invitation(endpoint, room: room)) else { throw SignalingProblem.card }
    }

    @MainActor
    func encode(by identity: PairingIdentity) throws -> String {
        guard fingerprint == identity.fingerprint else { throw SignalingProblem.card }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
        return try SignalQR.Kind.signalServer.prefix + SignalSocket.encode(identity.signServerCard(bytes) + bytes)
    }

    @MainActor
    static func read(_ input: String, identity: PairingIdentity) throws -> (card: Self, registration: UUID) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = SignalQR.Kind.signalServer.prefix
        guard text.hasPrefix(prefix), text.utf8.count <= 4096 else { throw SignalingProblem.card }
        let encoded = String(text.dropFirst(prefix.count))
        guard let bytes = try? APNSGateway.decodeBase64URL(encoded), bytes.count > 64,
              SignalSocket.encode(bytes) == encoded else { throw SignalingProblem.card }
        let payload = Data(bytes.dropFirst(64))
        guard let card = try? JSONDecoder().decode(Self.self, from: payload),
              card.fingerprint != identity.fingerprint else { throw SignalingProblem.card }
        try card.validate()
        let registration = try identity.verifyServerCard(payload, signature: Data(bytes.prefix(64)), from: card.fingerprint)
        return (card, registration)
    }
}

struct SignalingDestination: Equatable, Codable {
    let card: SignalingCard
    let registration: UUID
    let pass: String?
    /// Set only after the user reviews a different URL in this Mac's invitation.
    var invitationOverride: Bool?
}

struct SignalingHost: Equatable, Codable {
    let endpoint: URL
    let pass: String?
}

enum ExchangeServerChoice: String, Codable {
    case jika, custom
}

/// Persist the settings and access passes in the same device-only Keychain
/// namespace as trust. Re-pairing the same public identity gets a new record ID.
struct SignalingBook: Equatable, Codable {
    var host: SignalingHost?
    // A nil selection preserves the independent host, registration and peer
    // choices from earlier versions until the user explicitly picks a server.
    var selection: ExchangeServerChoice?
    var registrationServer: URL?
    var enrollmentEndpoint: URL? {
        if selection == .jika { return SignalingServer.official }
        return registrationServer ?? (usesOfficial ? SignalingServer.official : nil)
    }
    var destinations: [String: SignalingDestination] = [:]
    // Missing fields in existing private profiles keep those overrides. A user
    // stopping the listener must not implicitly turn the official listener on.
    var stoppedListening: Bool?
    var allowOfficial: Bool?
    private static let account = "signaling.book.v1"

    var usesOfficial: Bool { selection.map { $0 == .jika } ?? allowOfficial ?? true }

    /// A mixed legacy configuration has no single truthful radio selection.
    var displayedChoice: ExchangeServerChoice? {
        if let selection { return selection }
        let privateHost = host.flatMap { $0.endpoint == SignalingServer.official ? nil : $0.endpoint }
        let profiles = destinations.values.filter { $0.invitationOverride != true }
        if usesOfficial {
            return privateHost == nil && registrationServer == nil && profiles.isEmpty ? .jika : nil
        }
        if let privateHost, privateHost != registrationServer { return nil }
        if profiles.contains(where: { $0.card.endpoint != registrationServer }) { return nil }
        return .custom
    }

    var customEndpoint: URL? {
        if let registrationServer { return registrationServer }
        if let host, host.endpoint != SignalingServer.official { return host.endpoint }
        // A single legacy card can prefill the field but never starts a listener.
        let saved = Set(destinations.values.filter { $0.invitationOverride != true }.map { $0.card.endpoint })
        return saved.count == 1 ? saved.first : nil
    }

    /// Keep inactive cards, including their room-specific pass, for when the
    /// user switches back. Never send a card or a pass to another server.
    func activeCard(for fingerprint: String) -> SignalingDestination? {
        guard let saved = destinations[fingerprint] else { return nil }
        if saved.invitationOverride == true { return saved }
        switch selection {
        case .jika: return nil
        case .custom: return saved.card.endpoint == registrationServer ? saved : nil
        case nil: return saved
        }
    }

    func acceptsCard(for url: URL) -> Bool {
        url != SignalingServer.official && (displayedChoice == nil || (displayedChoice == .custom && registrationServer == url))
    }

    var receiver: SignalingHost? { stoppedListening == true ? nil : configuredReceiver }

    var configuredReceiver: SignalingHost? {
        if selection != .jika, let host, host.endpoint != SignalingServer.official {
            guard selection == nil || host.endpoint == registrationServer else { return nil }
            return host
        }
        return usesOfficial ? SignalingHost(endpoint: SignalingServer.official, pass: nil) : nil
    }

    // Automatic JIKA rooms use the pair's trust without downloading a setup card.
    @MainActor
    func destination(for fingerprint: String, identity: PairingIdentity) throws -> SignalingDestination {
        guard let registration = try identity.registeredPeerDataStoreIdentifiers()[fingerprint] else {
            throw PairingError.missingPeer
        }
        if let saved = activeCard(for: fingerprint) {
            guard saved.registration == registration else { throw PairingError.withdrawnPairing }
            return saved
        }
        guard usesOfficial else { throw SignalingProblem.access }
        let key = try identity.signalPair(peer: fingerprint, host: false).roomKey()
        let card = try SignalingCard(fingerprint: fingerprint, endpoint: SignalingServer.official, key: key)
        return SignalingDestination(card: card, registration: registration, pass: nil)
    }

    @MainActor
    func permits(_ destination: SignalingDestination, identity: PairingIdentity) -> Bool {
        let peer = destination.card.fingerprint
        guard identity.browserDataStoreIdentifier(for: peer) == destination.registration else { return false }
        if let saved = activeCard(for: peer) { return saved == destination }
        return usesOfficial && destination.card.endpoint == SignalingServer.official
    }

    @MainActor
    static func load(_ identity: PairingIdentity) throws -> Self {
        try update(identity) { _ in }
    }

    // Use the trust store's revision check even for changes to just one Mac.
    // Remove stale credentials whenever the corresponding registration disappears.
    @discardableResult
    @MainActor
    static func update(_ identity: PairingIdentity, _ change: (inout Self) -> Void) throws -> Self {
        var result = Self()
        let encoder = PropertyListEncoder()
        _ = try identity.trustStore.update(account: account, initial: { try encoder.encode(Self()) }) { data in
            let stored = try PropertyListDecoder().decode(Self.self, from: data)
            var value = stored
            change(&value)
            let peers = try identity.registeredPeerDataStoreIdentifiers()
            value.destinations = value.destinations.filter { key, destination in
                destination.card.environment == SignalingServer.environment &&
                    (destination.card.endpoint != SignalingServer.official ||
                        (destination.invitationOverride == true && destination.pass == nil)) &&
                    destination.card.fingerprint == key && peers[key] == destination.registration
            }
            result = value
            return stored == value ? data : try encoder.encode(value)
        }
        return result
    }

    #if os(macOS)
    @MainActor
    static func hostKey(for endpoint: URL, identity: PairingIdentity) throws -> Curve25519.Signing.PrivateKey {
        let digest = SHA256.hash(data: Data(endpoint.absoluteString.utf8))
        let account = "signaling.room.v1." + SignalSocket.encode(Data(digest))
        let raw = try identity.trustStore.read(account: account) { Curve25519.Signing.PrivateKey().rawRepresentation }
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }
    #endif
}
