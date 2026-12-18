import CryptoKit
import Foundation
import Security

enum PairingError: LocalizedError {
    case invalidCode, ownCode, peerLimit, missingPeer, withdrawnPairing, invalidToken, expired, replay, offerLimit, wrongSession, keychain(OSStatus)
    var errorDescription: String? {
        switch self {
        case .invalidCode: return L("pairing.device.public.key.unreadable")
        case .ownCode: return L("pairing.self.invalid")
        case .peerLimit: return L("pairing.device.limit")
        case .missingPeer: return L("pairing.peer.required")
        case .withdrawnPairing: return L("pairing.device.unpaired")
        case .invalidToken: return L("connection.code.unverified")
        case .expired: return L("connection.code.expired")
        case .replay: return L("exchange.offer.already.used")
        case .offerLimit: return L("connection.code.limit")
        case .wrongSession: return L("exchange.answer.offer.mismatch")
        case let .keychain(status): return L(.pairingKeychainError(status))
        }
    }
}

@MainActor
final class PairingIdentity {
    private struct Registration: Equatable, Codable {
        let keys: Data
        let id: UUID
        let pairingRevision: UUID?

        init(keys: Data, id: UUID = UUID(), pairingRevision: UUID? = nil) {
            self.keys = keys
            self.id = id
            self.pairingRevision = pairingRevision
        }
    }

    private struct Peer {
        let registration: Registration
        let fingerprint: String
        let verifier: Curve25519.Signing.PublicKey
        let encryptionKey: Curve25519.KeyAgreement.PublicKey

        var keys: Data { registration.keys }
    }

    private struct Registry: Codable {
        var registrations: [Registration] = []
        var selection: String?
        var personalRevocations: [String: UUID] = [:]
        var retiredRevisions: [String: UUID] = [:]
        var offers: [String: ConsumedOffer] = [:]

        var peers: [Peer] { registrations.compactMap(PairingIdentity.peer) }
        var selected: Peer? { peers.first { $0.fingerprint == selection } ?? peers.first }
    }

    private struct ConsumedOffer: Codable {
        let deadline: TimeInterval
        // A nil registration keeps a replay record after the device is forgotten.
        let registration: Registration?
        var protocolVersion: Int = 1
    }

    struct ProtocolRejection: LocalizedError {
        let id: UUID
        let fingerprint: String
        let deadline: Date
        let token: String
        let reason: JIKAProtocolVersion.Failure
        var errorDescription: String? { reason.errorDescription }
    }

    enum ConnectionRejectionReason: UInt8, LocalizedError {
        // Older hosts can still report a simultaneous connection limit.
        case capacity = 1
        case alreadyConnected = 2

        var errorDescription: String? {
            switch self {
            case .capacity:
                return L("connection.mac.limit")
            case .alreadyConnected:
                return L("connection.mac.duplicate")
            }
        }
    }

    private static let context = Data("PeerLink/signaling/v1".utf8)
    private static let ttl: TimeInterval = 300
    private static let maximumPeers = 64
    private static let maximumConsumedOffers = 256
    // One registered device cannot fill the shared record and lock the other devices out.
    private static let maximumConsumedOffersPerPeer = 128
    // Version refusals and the records of forgotten devices carry no registration and share this allowance.
    private static let maximumUnattributedOffers = 64
    private static let obsoletePreferenceKeys = [
        "pairedPublicKeys.v1", "pairedPublicKeys.v2", "usedOffers.v1", "usedOffers.v2", "terminal.people.v1.mac"
    ]
    private static let protectedIdentityMarker = Data("JIKA.protectedTrust.v1".utf8)
    private static let trustAccount = "registeredPeers"
    let trustStore: ProtectedTrustStore
    private let signing: Curve25519.Signing.PrivateKey
    private let decryption: Curve25519.KeyAgreement.PrivateKey
    private let defaults: UserDefaults
    private let now: () -> Date
    private let supportedProtocolVersions: [Int]
    private var pending: (id: UUID, deadline: Date, peer: Peer, offeredVersions: [Int])?
    private var isolatesSelection = false
    private var sessionSelection: String?
    private(set) var verifiedSignalingKeys: ConnectionSignaling?
    private var publicKeys: Data { signing.publicKey.rawRepresentation + decryption.publicKey.rawRepresentation }

    convenience init() throws {
        guard let bundleID = Bundle.main.bundleIdentifier else { throw PairingError.keychain(errSecParam) }
        try self.init(keychainService: bundleID + ".deviceIdentity.v1")
    }

    convenience init(keychainService: String, defaults: UserDefaults = .standard) throws {
        let keys = try Self.loadKeys(service: keychainService)
        try self.init(keyMaterial: keys.material, defaults: defaults, now: Date.init,
                      supportedProtocolVersions: JIKAProtocolVersion.supported) { fingerprint in
            ProtectedTrustStore(service: keychainService + keys.trustNamespace + fingerprint)
        }
    }

    convenience init(keyMaterial: Data, defaults: UserDefaults, now: @escaping () -> Date,
                     supportedProtocolVersions: [Int] = JIKAProtocolVersion.supported,
                     trustStore: ProtectedTrustStore? = nil) throws {
        try self.init(keyMaterial: keyMaterial, defaults: defaults, now: now, supportedProtocolVersions: supportedProtocolVersions) {
            trustStore ?? .testing(defaults: defaults, namespace: $0)
        }
    }

    private init(keyMaterial: Data, defaults: UserDefaults, now: @escaping () -> Date,
                 supportedProtocolVersions: [Int], makeStore: (String) -> ProtectedTrustStore) throws {
        guard keyMaterial.count == 64 else { throw PairingError.invalidCode }
        guard JIKAProtocolVersion.valid(supportedProtocolVersions) else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        signing = try .init(rawRepresentation: keyMaterial.prefix(32))
        decryption = try .init(rawRepresentation: keyMaterial.suffix(32))
        self.defaults = defaults
        self.now = now
        self.supportedProtocolVersions = supportedProtocolVersions
        let publicKeys = signing.publicKey.rawRepresentation + decryption.publicKey.rawRepresentation
        self.trustStore = makeStore(ConnectionPublicKeys.fingerprint(of: publicKeys))
        for key in Self.obsoletePreferenceKeys { defaults.removeObject(forKey: key) }
        let data = try self.trustStore.read(account: Self.trustAccount) { try PropertyListEncoder().encode(Registry()) }
        _ = try decodeRegistry(data)
        BrowserWebsiteStore.resumeRemoval(in: defaults)
    }

    private init(signing: Curve25519.Signing.PrivateKey, decryption: Curve25519.KeyAgreement.PrivateKey,
                 defaults: UserDefaults, now: @escaping () -> Date, supportedProtocolVersions: [Int],
                 trustStore: ProtectedTrustStore) {
        self.signing = signing
        self.decryption = decryption
        self.defaults = defaults
        self.now = now
        self.supportedProtocolVersions = supportedProtocolVersions
        self.trustStore = trustStore
    }

    func makeSessionIdentity(isolatingSelection: Bool = false) -> PairingIdentity {
        let identity = PairingIdentity(signing: signing, decryption: decryption, defaults: defaults, now: now,
                                       supportedProtocolVersions: supportedProtocolVersions, trustStore: trustStore)
        if isolatingSelection {
            identity.isolatesSelection = true
            identity.sessionSelection = peerFingerprint
        }
        return identity
    }

    var pairingCode: String { "PLK1." + publicKeys.base64EncodedString() }
    var apnsOwnerPublicKey: String { APNSGateway.base64URL(signing.publicKey.rawRepresentation) }

    func signPushBody(_ body: String, purpose: APNSGateway.SignaturePurpose) throws -> Data {
        try signing.signature(for: purpose.signedBytes(body))
    }

    static func pushVerifier(for code: String) throws -> Curve25519.Signing.PublicKey {
        try .init(rawRepresentation: decodePairingCode(code).prefix(32))
    }
    var fingerprint: String { ConnectionPublicKeys.fingerprint(of: publicKeys) }
    var peerFingerprint: String? { selectedPeer(in: registry())?.fingerprint }
    var registeredPeerFingerprints: [String] { registry().peers.map(\.fingerprint) }

    func browserDataStoreIdentifier(for fingerprint: String) -> UUID? {
        registry().peers.first { $0.fingerprint == fingerprint }?.registration.id
    }

    func browserTabStore(for fingerprint: String) -> BrowserTabStore? {
        browserDataStoreIdentifier(for: fingerprint).map { BrowserTabStore(registration: $0, defaults: defaults) }
    }

    func browserBookmarks(for fingerprint: String) -> BrowserBookmarks {
        guard let registrationID = registry().peers.first(where: { $0.fingerprint == fingerprint })?.registration.id else {
            return BrowserBookmarks()
        }
        // An open sheet from an old pairing must not recreate bookmarks after removal and re-pairing.
        return BrowserBookmarks(peer: fingerprint, defaults: defaults) {
            self.registry().peers.contains { $0.fingerprint == fingerprint && $0.registration.id == registrationID }
        }
    }

    func registeredPushSigningKey(for fingerprint: String) -> String? {
        registry().peers.first { $0.fingerprint == fingerprint }.map {
            APNSGateway.base64URL($0.verifier.rawRepresentation)
        }
    }
    var personalRevocations: [String: UUID] {
        get throws { try readRegistry().personalRevocations }
    }

    // Devices paired before pairing revisions were published share the legacy revision.
    private static let legacyPersonalRevision = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    func recognizesPersonalRevocation(_ revision: UUID, from fingerprint: String) -> Bool {
        guard let peer = registry().peers.first(where: { $0.fingerprint == fingerprint }) else { return false }
        return (peer.registration.pairingRevision ?? Self.legacyPersonalRevision) == revision
    }

    private func signalingKeys(for peer: Peer) -> ConnectionSignaling {
        ConnectionSignaling(local: .init(signing: signing.publicKey, agreement: decryption.publicKey),
                            peer: .init(signing: peer.verifier, agreement: peer.encryptionKey))
    }

    private static func decodePairingCode(_ code: String) throws -> Data {
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("PLK1."), value.count < 128,
              let keys = Data(base64Encoded: String(value.dropFirst(5))), keys.count == 64 else {
            throw PairingError.invalidCode
        }
        return keys
    }

    static func fingerprint(forPairingCode code: String) throws -> String {
        ConnectionPublicKeys.fingerprint(of: try decodePairingCode(code))
    }

    func sealTerminalAlert(_ message: String, to fingerprint: String) throws -> String {
        guard let peer = registry().peers.first(where: { $0.fingerprint == fingerprint }) else {
            throw APNSGatewayError.unpaired
        }
        return try sealMessage(message, recipient: peer.encryptionKey, context: Self.terminalAlertContext)
    }

    private static let terminalAlertContext = Data("jika.terminal.alert.v1".utf8)

    func openTerminalAlert(_ frame: String) throws -> String {
        try openEnrollment(frame, context: Self.terminalAlertContext)
    }

    // Initial enrollment uses the peer's public encryption key before it has a registry entry.
    // Both plaintexts are separately signed and verified against the invitation transcript.
    func sealEnrollment(_ message: String, to code: String, context: Data) throws -> String {
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Self.decodePairingCode(code).suffix(32))
        return try sealMessage(message, recipient: recipient, context: context)
    }

    private func sealMessage(_ message: String, recipient: Curve25519.KeyAgreement.PublicKey, context: Data) throws -> String {
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: ConnectionSignaling.cipherSuite, info: context)
        let ciphertext = try sender.seal(Data(message.utf8))
        return APNSGateway.base64URL(sender.encapsulatedKey + ciphertext)
    }

    func openEnrollment(_ frame: String, context: Data) throws -> String {
        guard frame.utf8.count <= 4096 else { throw APNSGatewayError.tooLarge }
        let bytes = try APNSGateway.decodeBase64URL(frame)
        guard bytes.count > 48 else { throw APNSGatewayError.invalidResponse }
        var recipient = try HPKE.Recipient(privateKey: decryption, ciphersuite: ConnectionSignaling.cipherSuite,
                                           info: context, encapsulatedKey: Data(bytes.prefix(32)))
        let message = try recipient.open(bytes.dropFirst(32))
        guard let value = String(data: message, encoding: .utf8) else { throw APNSGatewayError.invalidResponse }
        return value
    }

    private nonisolated static func peer(_ registration: Registration) -> Peer? {
        let keys = registration.keys
        guard keys.count == 64,
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: keys.prefix(32)),
              let encryptionKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keys.suffix(32)) else { return nil }
        return Peer(registration: registration, fingerprint: ConnectionPublicKeys.fingerprint(of: keys),
                    verifier: verifier, encryptionKey: encryptionKey)
    }

    private func decodeRegistry(_ data: Data) throws -> Registry {
        guard var registry = try? PropertyListDecoder().decode(Registry.self, from: data) else {
            throw PairingError.keychain(errSecDecode)
        }
        let peers = registry.peers
        let fingerprints = Set(peers.map(\.fingerprint))
        guard peers.count == registry.registrations.count, peers.count <= Self.maximumPeers,
              !peers.contains(where: { $0.keys == publicKeys }),
              fingerprints.count == peers.count, Set(registry.registrations.map(\.id)).count == peers.count,
              registry.selection.map(fingerprints.contains) ?? peers.isEmpty else { throw PairingError.keychain(errSecDecode) }
        let time = now().timeIntervalSince1970
        registry.offers = registry.offers.filter { $0.value.deadline > time }
        return registry
    }

    private func readRegistry() throws -> Registry {
        let data = try trustStore.read(account: Self.trustAccount) { throw PairingError.keychain(errSecItemNotFound) }
        return try decodeRegistry(data)
    }

    // UI queries expose no trusted peers while the protected store is unavailable.
    private func registry() -> Registry { (try? readRegistry()) ?? Registry() }

    func registeredPeerDataStoreIdentifiers() throws -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: try readRegistry().peers.map { ($0.fingerprint, $0.registration.id) })
    }

    private func updateRegistry<T>(_ mutation: (inout Registry) throws -> T) throws -> T {
        var result: T?
        _ = try trustStore.update(account: Self.trustAccount, initial: { throw PairingError.keychain(errSecItemNotFound) }) { data in
            var registry = try decodeRegistry(data)
            result = try mutation(&registry)
            return try PropertyListEncoder().encode(registry)
        }
        guard let result else { throw PairingError.keychain(errSecInternalError) }
        return result
    }

    private func selectedPeer(in registry: Registry) -> Peer? {
        if isolatesSelection { return registry.peers.first { $0.fingerprint == sessionSelection } }
        return registry.selected
    }

    func selectPeer(fingerprint: String) throws {
        guard let peer = try readRegistry().peers.first(where: { $0.fingerprint == fingerprint }) else { throw PairingError.missingPeer }
        try selectRegisteredPeer(peer)
    }

    private func selectRegisteredPeer(_ peer: Peer) throws {
        if isolatesSelection {
            sessionSelection = peer.fingerprint
            return
        }
        try updateRegistry { registry in
            guard registry.registrations.contains(peer.registration) else { throw PairingError.missingPeer }
            registry.selection = peer.fingerprint
        }
    }

    func pair(with code: String, pairingRevision: UUID? = nil) throws {
        let keys = try Self.decodePairingCode(code)
        guard keys != publicKeys else { throw PairingError.ownCode }
        guard let peer = Self.peer(Registration(keys: keys, pairingRevision: pairingRevision)) else {
            throw PairingError.invalidCode
        }
        let replacedID: UUID? = try updateRegistry { registry in
            if let pairingRevision, registry.retiredRevisions[peer.fingerprint] == pairingRevision {
                throw PairingError.withdrawnPairing
            }
            var previousID: UUID?
            if let index = registry.peers.firstIndex(where: { $0.fingerprint == peer.fingerprint }) {
                let known = registry.registrations[index]
                guard known.keys == keys else { throw PairingError.invalidCode }
                guard let pairingRevision, pairingRevision != known.pairingRevision else {
                    if !isolatesSelection { registry.selection = peer.fingerprint }
                    return nil
                }
                registry.registrations[index] = peer.registration
                previousID = known.id
            } else {
                guard registry.registrations.count < Self.maximumPeers else { throw PairingError.peerLimit }
                registry.registrations.append(peer.registration)
            }
            if pairingRevision != nil { registry.personalRevocations.removeValue(forKey: peer.fingerprint) }
            registry.selection = peer.fingerprint
            return previousID
        }
        if isolatesSelection { sessionSelection = peer.fingerprint }
        if let replacedID { retireRegistration(replacedID) }
    }

    private func retireRegistration(_ id: UUID) {
        #if os(iOS)
        TerminalPreviewKeyStore.retire(registration: id, defaults: defaults)
        #endif
        BrowserWebsiteStore.retire(id, defaults: defaults)
    }

    func forgetPeer() throws {
        guard let peer = selectedPeer(in: try readRegistry()) else { return }
        try forgetPeer(peer.fingerprint, announceToAccount: false)
    }

    func forgetPeer(_ fingerprint: String, announceToAccount: Bool) throws {
        let removed: Registration? = try updateRegistry { registry in
            let peers = registry.peers
            guard let index = peers.firstIndex(where: { $0.fingerprint == fingerprint }) else { return nil }
            let wasSelected = registry.selected?.fingerprint == fingerprint
            let registration = registry.registrations.remove(at: index)
            registry.offers = registry.offers.mapValues { offer in
                offer.registration == registration ? ConsumedOffer(deadline: offer.deadline, registration: nil) : offer
            }
            let revision = registration.pairingRevision ?? Self.legacyPersonalRevision
            registry.retiredRevisions[fingerprint] = revision
            if announceToAccount { registry.personalRevocations[fingerprint] = revision }
            if wasSelected {
                let remaining = registry.peers
                registry.selection = remaining.isEmpty ? nil : remaining[index % remaining.count].fingerprint
            }
            return registration
        }
        guard let removed else { return }
        if pending?.peer.registration == removed { pending = nil }
        BrowserBookmarks.forget(fingerprint, defaults: defaults)
        retireRegistration(removed.id)
    }

    func makeOffer(sdp: String, to fingerprint: String? = nil, replacing previous: UUID? = nil) throws -> (token: String, id: UUID, deadline: Date) {
        let registry = try readRegistry()
        let recipient = if let fingerprint {
            registry.peers.first { $0.fingerprint == fingerprint }
        } else {
            selectedPeer(in: registry)
        }
        guard let peer = recipient else { throw PairingError.missingPeer }
        let id = UUID()
        let created = now()
        let versions = supportedProtocolVersions
        let description = try JIKAProtocolSDP.registeredOffer(sdp, supported: versions, replacing: previous)
        let token = try seal(.init(kind: .offer, id: id, issuedAt: created, sdp: description), to: peer)
        let deadline = created.addingTimeInterval(Self.ttl)
        pending = (id, deadline, peer, versions)
        return (token, id, deadline)
    }

    struct VerifiedOffer {
        let sdp: String
        let id: UUID
        let deadline: Date
        let replacing: UUID?
    }

    func readOffer(_ token: String, matching expectedID: UUID? = nil,
                   from expectedFingerprint: String? = nil,
                   allowedFingerprints: Set<String>? = nil) throws -> VerifiedOffer {
        let registry = try readRegistry()
        let peers = registry.peers.filter { peer in
            (expectedFingerprint == nil || peer.fingerprint == expectedFingerprint) &&
                (allowedFingerprints?.contains(peer.fingerprint) ?? true)
        }
        let (offer, peer) = try open(token, kind: .offer, from: peers)
        guard expectedID == nil || expectedID == offer.id else { throw PairingError.invalidToken }
        let id = offer.id.uuidString
        let deadline = offer.issuedAt.addingTimeInterval(Self.ttl)
        let details = try JIKAProtocolSDP.readRegisteredOffer(offer.sdp)
        let selected: Int
        do {
            selected = try JIKAProtocolVersion.negotiate(details.supported, local: supportedProtocolVersions)
        } catch let reason as JIKAProtocolVersion.Failure where reason != .invalidNegotiation {
            let rejected = RegisteredSignalDescription(kind: .answer, id: offer.id, issuedAt: now(), sdp: "",
                                                      rejectionVersions: supportedProtocolVersions)
            let token = try seal(rejected, to: peer)
            // Remember the attempt, without authorizing a subsequent normal answer.
            try recordOffer(ConsumedOffer(deadline: deadline.timeIntervalSince1970, registration: nil), id: id, peer: peer)
            throw ProtocolRejection(id: offer.id, fingerprint: peer.fingerprint, deadline: deadline, token: token, reason: reason)
        }
        try recordOffer(ConsumedOffer(deadline: deadline.timeIntervalSince1970,
                                     registration: peer.registration, protocolVersion: selected), id: id, peer: peer)
        if isolatesSelection { sessionSelection = peer.fingerprint }
        verifiedSignalingKeys = signalingKeys(for: peer)
        return VerifiedOffer(sdp: details.sdp, id: offer.id, deadline: deadline, replacing: details.replacing)
    }

    private func recordOffer(_ offer: ConsumedOffer, id: String, peer: Peer) throws {
        try updateRegistry { registry in
            guard registry.registrations.contains(peer.registration) else { throw PairingError.missingPeer }
            guard registry.offers[id] == nil else { throw PairingError.replay }
            guard registry.offers.count < Self.maximumConsumedOffers else { throw PairingError.offerLimit }
            // Count by key, so replacing a device's registration does not hand it a fresh allowance.
            let held = registry.offers.values.reduce(0) { $0 + ($1.registration?.keys == offer.registration?.keys ? 1 : 0) }
            guard held < (offer.registration == nil ? Self.maximumUnattributedOffers : Self.maximumConsumedOffersPerPeer) else {
                throw PairingError.offerLimit
            }
            registry.offers[id] = offer
            if offer.registration != nil, !isolatesSelection { registry.selection = peer.fingerprint }
        }
    }

    func makeAnswer(sdp: String, for id: UUID) throws -> String {
        let registry = try readRegistry()
        guard let offer = registry.offers[id.uuidString], let registration = offer.registration,
              let peer = registry.peers.first(where: { $0.registration == registration }) else { throw PairingError.expired }
        let selected = try JIKAProtocolVersion.validateSelection(offer.protocolVersion, local: supportedProtocolVersions)
        let description = try JIKAProtocolSDP.answer(sdp, selected: selected)
        return try seal(.init(kind: .answer, id: id, issuedAt: now(), sdp: description), to: peer)
    }

    func makeConnectionRejection(id: UUID, deadline: Date, reason: ConnectionRejectionReason) throws -> String {
        let registry = try readRegistry()
        guard let offer = registry.offers[id.uuidString], offer.deadline == deadline.timeIntervalSince1970,
              let registration = offer.registration,
              let peer = registry.peers.first(where: { $0.registration == registration }) else { throw PairingError.expired }
        return try seal(.init(kind: .answer, id: id, issuedAt: now(), sdp: "", connectionRejection: reason), to: peer)
    }

    func readAnswer(_ token: String, for id: UUID, updateSelection: Bool = true) throws -> String {
        guard let pending, id == pending.id else { throw PairingError.wrongSession }
        guard pending.deadline > now() else { throw PairingError.expired }
        let registry = try readRegistry()
        guard registry.registrations.contains(pending.peer.registration) else { throw PairingError.missingPeer }
        let (answer, peer) = try open(token, kind: .answer, from: [pending.peer])
        guard answer.id == id else { throw PairingError.wrongSession }
        self.pending = nil
        if let refusal = answer.connectionRejection { throw refusal }
        if let rejection = answer.rejectionVersions {
            // A rejection from a peer with an overlapping version is malformed.
            _ = try JIKAProtocolVersion.negotiate(rejection, local: pending.offeredVersions)
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        let details = try JIKAProtocolSDP.readAnswer(answer.sdp)
        _ = try JIKAProtocolVersion.validateSelection(details.selected, offered: pending.offeredVersions, local: supportedProtocolVersions)
        if updateSelection { try selectRegisteredPeer(peer) }
        verifiedSignalingKeys = signalingKeys(for: peer)
        return details.sdp
    }

    // Fixed-width header: Ed25519 signature (64 bytes), HPKE encapsulated X25519 key (32 bytes).
    private func seal(_ message: RegisteredSignalDescription, to peer: Peer) throws -> String {
        guard let plaintext = message.encodedPayload() else { throw PairingError.invalidToken }
        let info = Self.context + publicKeys + peer.keys
        var sender = try HPKE.Sender(recipientKey: peer.encryptionKey, ciphersuite: ConnectionSignaling.cipherSuite, info: info)
        let sealed = try sender.seal(plaintext)
        let body = sender.encapsulatedKey + sealed
        let signature = try signing.signature(for: info + body)
        return "PLS1." + (signature + body).base64EncodedString()
    }

    private func open(_ token: String, kind: RegisteredSignalDescription.Kind, from peers: [Peer])
        throws -> (RegisteredSignalDescription, Peer) {
        guard !peers.isEmpty else { throw PairingError.missingPeer }
        guard token.utf8.count <= 192 * 1024 + 16 else { throw PairingError.invalidToken }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 192 * 1024, value.hasPrefix("PLS1."),
              let wire = Data(base64Encoded: String(value.dropFirst(5))), wire.count > 112 else {
            throw PairingError.invalidToken
        }
        let local = publicKeys
        let signature = wire.prefix(64), signedBody = wire.dropFirst(64)
        guard let peer = peers.first(where: { peer in
            peer.verifier.isValidSignature(signature, for: Self.context + peer.keys + local + signedBody)
        }) else {
            throw PairingError.invalidToken
        }
        let info = Self.context + peer.keys + local
        let kemKey = wire.subdata(in: 64..<96)
        var recipient = try HPKE.Recipient(privateKey: decryption, ciphersuite: ConnectionSignaling.cipherSuite,
                                           info: info, encapsulatedKey: kemKey)
        let plaintext = try recipient.open(wire.dropFirst(96))
        guard let message = RegisteredSignalDescription.decodePayload(plaintext), message.kind == kind else {
            throw PairingError.invalidToken
        }
        let age = now().timeIntervalSince(message.issuedAt)
        guard age >= -30, age < Self.ttl else { throw PairingError.expired }
        return (message, peer)
    }

    private static func loadKeys(service: String) throws -> (material: Data, trustNamespace: String) {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "device"
        ]
        var query = item
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        func existing() throws -> (Data, String)? {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw PairingError.keychain(status) }
            guard let attributes = result as? [String: Any], let data = attributes[kSecValueData as String] as? Data else {
                throw PairingError.keychain(errSecDecode)
            }
            let marker = attributes[kSecAttrGeneric as String] as? Data
            // Only identities created with this exact marker have a protected-only original store.
            // Keep older identities' private keys, but isolate their new registry and permissions.
            return (data, marker == protectedIdentityMarker ? ".trust." : ".trust.v2.")
        }
        if let keys = try existing() { return keys }
        let data = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        var newItem = item
        newItem[kSecValueData as String] = data
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        newItem[kSecAttrGeneric as String] = protectedIdentityMarker
        let added = SecItemAdd(newItem as CFDictionary, nil)
        if added == errSecDuplicateItem, let keys = try existing() { return keys }
        guard added == errSecSuccess else { throw PairingError.keychain(added) }
        return (data, ".trust.")
    }
}
