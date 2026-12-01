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
    private struct Registration: Equatable {
        let keys: Data
        let id: UUID
        let pairingRevision: UUID?

        init(keys: Data, id: UUID = UUID(), pairingRevision: UUID? = nil) {
            self.keys = keys
            self.id = id
            self.pairingRevision = pairingRevision
        }

        init?(stored: Any?) {
            guard let record = stored as? [String: Any], let keys = record["keys"] as? Data, keys.count == 64,
                  let value = record["id"] as? String, let id = UUID(uuidString: value) else { return nil }
            self.init(keys: keys, id: id, pairingRevision: (record["pairingRevision"] as? String).flatMap(UUID.init(uuidString:)))
        }

        var stored: [String: Any] {
            var result: [String: Any] = ["keys": keys, "id": id.uuidString]
            result["pairingRevision"] = pairingRevision?.uuidString
            return result
        }
    }

    private struct Peer {
        let registration: Registration
        let fingerprint: String
        let verifier: Curve25519.Signing.PublicKey
        let encryptionKey: Curve25519.KeyAgreement.PublicKey

        var keys: Data { registration.keys }
    }

    private struct Registry {
        var peers: [Peer]
        var selection: String?
        var personalRevocations: [String: UUID] = [:]
        var retiredRevisions: [String: UUID] = [:]

        var selected: Peer? { peers.first { $0.fingerprint == selection } ?? peers.first }
    }

    private struct ConsumedOffer {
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
    private static let registeredKeys = "pairedPublicKeys.v2"
    private static let legacyPeerKey = "pairedPublicKeys.v1"
    private static let consumedOfferKey = "usedOffers.v2"
    private static let legacyConsumedOfferKey = "usedOffers.v1"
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

    convenience init(keychainService: String) throws {
        try self.init(keyMaterial: Self.loadKeys(service: keychainService), defaults: .standard, now: Date.init)
    }

    init(keyMaterial: Data, defaults: UserDefaults, now: @escaping () -> Date,
         supportedProtocolVersions: [Int] = JIKAProtocolVersion.supported) throws {
        guard keyMaterial.count == 64 else { throw PairingError.invalidCode }
        guard JIKAProtocolVersion.valid(supportedProtocolVersions) else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        signing = try .init(rawRepresentation: keyMaterial.prefix(32))
        decryption = try .init(rawRepresentation: keyMaterial.suffix(32))
        self.defaults = defaults
        self.now = now
        self.supportedProtocolVersions = supportedProtocolVersions
    }

    private init(signing: Curve25519.Signing.PrivateKey, decryption: Curve25519.KeyAgreement.PrivateKey,
                 defaults: UserDefaults, now: @escaping () -> Date, supportedProtocolVersions: [Int]) {
        self.signing = signing
        self.decryption = decryption
        self.defaults = defaults
        self.now = now
        self.supportedProtocolVersions = supportedProtocolVersions
    }

    func makeSessionIdentity(isolatingSelection: Bool = false) -> PairingIdentity {
        let identity = PairingIdentity(signing: signing, decryption: decryption, defaults: defaults, now: now,
                                       supportedProtocolVersions: supportedProtocolVersions)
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
    var personalRevocations: [String: UUID] { registry().personalRevocations }
    var retiredPairings: [String: UUID] { registry().retiredRevisions }

    // Devices paired before pairing revisions were published share the legacy revision.
    private static let legacyPersonalRevision = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    func recognizesPersonalRevocation(_ revision: UUID, from fingerprint: String) -> Bool {
        guard let peer = registry().peers.first(where: { $0.fingerprint == fingerprint }) else { return false }
        return (peer.registration.pairingRevision ?? Self.legacyPersonalRevision) == revision
    }

    func sharedWithdrawalSlot(for peer: String, owner: String, outgoing: Bool) -> SharedPairingSlot? {
        guard let registration = registry().peers.first(where: { $0.fingerprint == peer })?.registration else { return nil }
        return SharedPairingSlot(owner: owner, sender: outgoing ? fingerprint : peer,
                                 recipient: outgoing ? peer : fingerprint,
                                 revision: registration.pairingRevision ?? Self.legacyPersonalRevision)
    }

    func signSharedWithdrawal(to peer: String, owner: String) throws -> SharedPairingWithdrawal {
        guard let slot = sharedWithdrawalSlot(for: peer, owner: owner, outgoing: true) else { throw PairingError.missingPeer }
        return SharedPairingWithdrawal(slot: slot, signature: try signing.signature(for: slot.signedData))
    }

    func verifiesSharedWithdrawal(_ notice: SharedPairingWithdrawal, owner: String) -> Bool {
        let slot = notice.slot
        guard slot.owner == owner, slot.recipient == fingerprint, notice.signature.count == 64,
              let peer = registry().peers.first(where: { $0.fingerprint == slot.sender }),
              (peer.registration.pairingRevision ?? Self.legacyPersonalRevision) == slot.revision else { return false }
        return peer.verifier.isValidSignature(notice.signature, for: slot.signedData)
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

    // Initial enrollment uses the peer's public encryption key before it has a registry entry.
    // Both plaintexts are separately signed and verified against the invitation transcript.
    func sealEnrollment(_ message: String, to code: String, context: Data) throws -> String {
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Self.decodePairingCode(code).suffix(32))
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

    private static func peer(_ registration: Registration) -> Peer? {
        let keys = registration.keys
        guard keys.count == 64,
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: keys.prefix(32)),
              let encryptionKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keys.suffix(32)) else { return nil }
        return Peer(registration: registration, fingerprint: ConnectionPublicKeys.fingerprint(of: keys),
                    verifier: verifier, encryptionKey: encryptionKey)
    }

    private func registry() -> Registry {
        let local = publicKeys
        if let legacy = defaults.data(forKey: Self.legacyPeerKey) {
            defer { defaults.removeObject(forKey: Self.legacyPeerKey) }
            if defaults.object(forKey: Self.registeredKeys) == nil,
               legacy != local, let peer = Self.peer(Registration(keys: legacy)) {
                let migrated = Registry(peers: [peer], selection: peer.fingerprint)
                saveRegistry(migrated)
                return migrated
            }
        }
        let stored = defaults.dictionary(forKey: Self.registeredKeys)
        let registrations = stored?["peers"] as? [Any] ?? []
        var fingerprints: Set<String> = []
        let peers = registrations.prefix(Self.maximumPeers).compactMap { item -> Peer? in
            guard let record = Registration(stored: item), record.keys != local, let peer = Self.peer(record),
                  fingerprints.insert(peer.fingerprint).inserted else { return nil }
            return peer
        }
        let revisions = (stored?["personalRevocations"] as? [String: String] ?? [:]).compactMapValues(UUID.init(uuidString:))
        let retired = (stored?["retiredRevisions"] as? [String: String] ?? [:]).compactMapValues(UUID.init(uuidString:))
        return Registry(peers: peers, selection: stored?["selected"] as? String, personalRevocations: revisions,
                        retiredRevisions: retired)
    }

    private func saveRegistry(_ registry: Registry) {
        defaults.set(["peers": registry.peers.map(\.registration.stored), "selected": registry.selection ?? "",
                      "personalRevocations": registry.personalRevocations.mapValues(\.uuidString),
                      "retiredRevisions": registry.retiredRevisions.mapValues(\.uuidString)],
                     forKey: Self.registeredKeys)
    }

    private func select(_ peer: Peer, in registry: Registry) {
        if isolatesSelection {
            sessionSelection = peer.fingerprint
            return
        }
        guard registry.selection != peer.fingerprint else { return }
        var updated = registry
        updated.selection = peer.fingerprint
        saveRegistry(updated)
    }

    private func selectedPeer(in registry: Registry) -> Peer? {
        if isolatesSelection { return registry.peers.first { $0.fingerprint == sessionSelection } }
        return registry.selected
    }

    func selectPeer(fingerprint: String) throws {
        let registry = registry()
        guard let peer = registry.peers.first(where: { $0.fingerprint == fingerprint }) else { throw PairingError.missingPeer }
        select(peer, in: registry)
    }

    func pair(with code: String, pairingRevision: UUID? = nil) throws {
        let keys = try Self.decodePairingCode(code)
        guard keys != publicKeys else { throw PairingError.ownCode }
        guard let peer = Self.peer(Registration(keys: keys, pairingRevision: pairingRevision)) else {
            throw PairingError.invalidCode
        }
        var registry = registry()
        if let pairingRevision, registry.retiredRevisions[peer.fingerprint] == pairingRevision {
            throw PairingError.withdrawnPairing
        }
        if let index = registry.peers.firstIndex(where: { $0.fingerprint == peer.fingerprint }) {
            let known = registry.peers[index]
            guard known.keys == keys else { throw PairingError.invalidCode }
            guard let pairingRevision, pairingRevision != known.registration.pairingRevision else {
                select(known, in: registry)
                return
            }
            registry.peers[index] = peer
        } else {
            guard registry.peers.count < Self.maximumPeers else { throw PairingError.peerLimit }
            registry.peers.append(peer)
        }
        if pairingRevision != nil { registry.personalRevocations.removeValue(forKey: peer.fingerprint) }
        registry.selection = peer.fingerprint
        saveRegistry(registry)
    }

    func forgetPeer() {
        guard let fingerprint = peerFingerprint else { return }
        forgetPeer(fingerprint, announceToAccount: false)
    }

    func forgetPeer(_ fingerprint: String, announceToAccount: Bool) {
        var registry = registry()
        guard let index = registry.peers.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        let selected = registry.peers[index]
        let wasSelected = registry.selected?.fingerprint == fingerprint
        if pending?.peer.registration == selected.registration { pending = nil }
        saveConsumedOffers(consumedOffers().mapValues { offer in
            offer.registration == selected.registration ? ConsumedOffer(deadline: offer.deadline, registration: nil) : offer
        })
        registry.peers.remove(at: index)
        registry.retiredRevisions[fingerprint] = selected.registration.pairingRevision ?? Self.legacyPersonalRevision
        if announceToAccount {
            registry.personalRevocations[fingerprint] = selected.registration.pairingRevision ?? Self.legacyPersonalRevision
        }
        if wasSelected {
            registry.selection = registry.peers.isEmpty ? nil : registry.peers[index % registry.peers.count].fingerprint
        }
        saveRegistry(registry)
        BrowserBookmarks.forget(fingerprint, defaults: defaults)
    }

    func makeOffer(sdp: String, to fingerprint: String? = nil, replacing previous: UUID? = nil) throws -> (token: String, id: UUID, deadline: Date) {
        let registry = registry()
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
        let registry = registry()
        let peers = registry.peers.filter { peer in
            (expectedFingerprint == nil || peer.fingerprint == expectedFingerprint) &&
                (allowedFingerprints?.contains(peer.fingerprint) ?? true)
        }
        let (offer, peer) = try open(token, kind: .offer, from: peers)
        guard expectedID == nil || expectedID == offer.id else { throw PairingError.invalidToken }
        let id = offer.id.uuidString
        var consumed = consumedOffers()
        // Legacy records did not record a signer. They can reject a replay,
        // but cannot authorize an Answer for any registered key.
        let legacyDeadline = defaults.dictionary(forKey: Self.legacyConsumedOfferKey)?[id] as? TimeInterval ?? -.infinity
        guard consumed[id] == nil, legacyDeadline <= now().timeIntervalSince1970 else { throw PairingError.replay }
        guard consumed.count < Self.maximumConsumedOffers else { throw PairingError.offerLimit }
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
            consumed[id] = ConsumedOffer(deadline: deadline.timeIntervalSince1970, registration: nil)
            saveConsumedOffers(consumed)
            throw ProtocolRejection(id: offer.id, fingerprint: peer.fingerprint, deadline: deadline, token: token, reason: reason)
        }
        consumed[id] = ConsumedOffer(deadline: deadline.timeIntervalSince1970,
                                     registration: peer.registration, protocolVersion: selected)
        saveConsumedOffers(consumed)
        select(peer, in: registry)
        verifiedSignalingKeys = signalingKeys(for: peer)
        return VerifiedOffer(sdp: details.sdp, id: offer.id, deadline: deadline, replacing: details.replacing)
    }

    private func consumedOffers() -> [String: ConsumedOffer] {
        let time = now().timeIntervalSince1970
        let stored = defaults.dictionary(forKey: Self.consumedOfferKey) ?? [:]
        return stored.compactMapValues { item in
            guard let record = item as? [String: Any], let deadline = record["deadline"] as? TimeInterval,
                  deadline.isFinite, deadline > time else { return nil }
            return ConsumedOffer(deadline: deadline, registration: Registration(stored: record["peer"]),
                                 protocolVersion: record["protocolVersion"] as? Int ?? 1)
        }
    }

    private func saveConsumedOffers(_ offers: [String: ConsumedOffer]) {
        defaults.set(offers.mapValues { offer -> [String: Any] in
            var record: [String: Any] = ["deadline": offer.deadline, "protocolVersion": offer.protocolVersion]
            if let peer = offer.registration { record["peer"] = peer.stored }
            return record
        }, forKey: Self.consumedOfferKey)
    }

    func makeAnswer(sdp: String, for id: UUID) throws -> String {
        guard let offer = consumedOffers()[id.uuidString], let registration = offer.registration,
              let peer = registry().peers.first(where: { $0.registration == registration }) else { throw PairingError.expired }
        let selected = try JIKAProtocolVersion.validateSelection(offer.protocolVersion, local: supportedProtocolVersions)
        let description = try JIKAProtocolSDP.answer(sdp, selected: selected)
        return try seal(.init(kind: .answer, id: id, issuedAt: now(), sdp: description), to: peer)
    }

    func makeConnectionRejection(id: UUID, deadline: Date, reason: ConnectionRejectionReason) throws -> String {
        guard let offer = consumedOffers()[id.uuidString], offer.deadline == deadline.timeIntervalSince1970,
              let registration = offer.registration,
              let peer = registry().peers.first(where: { $0.registration == registration }) else { throw PairingError.expired }
        return try seal(.init(kind: .answer, id: id, issuedAt: now(), sdp: "", connectionRejection: reason), to: peer)
    }

    func readAnswer(_ token: String, for id: UUID, updateSelection: Bool = true) throws -> String {
        guard let pending, id == pending.id else { throw PairingError.wrongSession }
        guard pending.deadline > now() else { throw PairingError.expired }
        let registry = registry()
        guard registry.peers.contains(where: { $0.registration == pending.peer.registration }) else { throw PairingError.missingPeer }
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
        if updateSelection { select(peer, in: registry) }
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

    private static func loadKeys(service: String) throws -> Data {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "device"
        ]
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data { return data }
        guard status == errSecItemNotFound else { throw PairingError.keychain(status) }
        let data = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        var newItem = item
        newItem[kSecValueData as String] = data
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(newItem as CFDictionary, nil)
        if added == errSecDuplicateItem {
            let retry = SecItemCopyMatching(query as CFDictionary, &result)
            guard retry == errSecSuccess, let existing = result as? Data else { throw PairingError.keychain(retry) }
            return existing
        }
        guard added == errSecSuccess else { throw PairingError.keychain(added) }
        return data
    }
}
