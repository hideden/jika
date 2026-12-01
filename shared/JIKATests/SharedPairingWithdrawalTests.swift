import CloudKit
import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class SharedPairingWithdrawalTests: XCTestCase {
    private final class Mailbox: SharedPairingWithdrawalStore {
        var active = false
        var injected: [SharedPairingWithdrawal] = []
        var noticesBySlot: [SharedPairingSlot: SharedPairingWithdrawal] = [:]
        var consumed: Set<SharedPairingSlot> = []
        var reads = 0
        var writes = 0
        var blocker: (() async -> Void)?

        func publish(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation) async throws {
            writes += 1
            guard active else { throw CocoaError(.fileReadUnknown) }
            if !consumed.contains(notice.slot) { noticesBySlot[notice.slot] = notice }
        }

        func notices(for slots: [SharedPairingSlot], at location: CloudSignalLocation) async throws -> [SharedPairingWithdrawal] {
            reads += 1
            await blocker?()
            guard active else { throw CocoaError(.fileReadUnknown) }
            return injected + slots.compactMap { noticesBySlot[$0] }
        }

        func consume(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation) async throws {
            guard active else { throw CocoaError(.fileReadUnknown) }
            if noticesBySlot[notice.slot] == notice {
                noticesBySlot.removeValue(forKey: notice.slot)
                consumed.insert(notice.slot)
            }
        }
    }

    private func device() throws -> (PairingIdentity, UserDefaults) {
        let suite = "JIKA.withdrawal." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: keys, defaults: prefs, now: Date.init), prefs)
    }

    private func fixture() throws -> (Mailbox, PairingIdentity, UserDefaults, PairingIdentity, UserDefaults, PairingIdentity) {
        let mailbox = Mailbox(), (host, hostPrefs) = try device(), (phone, phonePrefs) = try device()
        let (other, _) = try device()
        let revision = UUID()
        try host.pair(with: phone.pairingCode, pairingRevision: revision)
        try phone.pair(with: host.pairingCode, pairingRevision: revision)
        try phone.pair(with: other.pairingCode, pairingRevision: UUID())
        try host.pair(with: other.pairingCode, pairingRevision: UUID())
        let owner = ["ownerFingerprint": host.fingerprint, "isOwner": true, "zoneOwnerName": CKCurrentUserDefaultName,
                     "accountName": "owner-account"] as [String: Any]
        let member = ["ownerFingerprint": host.fingerprint, "isOwner": false, "zoneOwnerName": "owner-account",
                      "accountName": "member-account"] as [String: Any]
        hostPrefs.set(try JSONSerialization.data(withJSONObject: owner), forKey: SessionModel.Role.mac.cloudLocationKey)
        phonePrefs.set(try JSONSerialization.data(withJSONObject: member), forKey: SessionModel.Role.phone.cloudLocationKey)
        let binding = [["location": owner, "fingerprints": [phone.fingerprint, other.fingerprint]]]
        hostPrefs.set(try JSONSerialization.data(withJSONObject: binding), forKey: SessionModel.Role.mac.cloudLocationKey + ".verifiedSharePeers")
        return (mailbox, host, hostPrefs, phone, phonePrefs, other)
    }

    private func model(_ key: PairingIdentity, prefs: UserDefaults, role: SessionModel.Role, mail: Mailbox) -> SessionModel {
        SessionModel(role: role, identityProvider: { key }, cloudStore: TestCloudMailbox(),
                     cloudPollInterval: .milliseconds(30), cloudPreferences: prefs, sharedWithdrawalStore: mail)
    }

    private func sync(_ model: SessionModel) {
        model.personalDiscovery.isActive = true
        model.refreshSharedWithdrawalSync()
    }

    private func until(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(description)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func testOfflineWithdrawalSurvivesRelaunchAndOnlyRemovesTheSignedPairing() async throws {
        let (mail, host, hostPrefs, phone, phonePrefs, other) = try fixture()
        let sender = model(host, prefs: hostPrefs, role: .mac, mail: mail)
        let recipient = model(phone, prefs: phonePrefs, role: .phone, mail: mail)
        let valid = try host.signSharedWithdrawal(to: phone.fingerprint, owner: host.fingerprint)
        sync(sender)
        await sender.unregisterDevice(phone.fingerprint)
        try await until("first offline write") { mail.writes > 0 }
        XCTAssertEqual(host.registeredPeerFingerprints, [other.fingerprint])
        XCTAssertTrue(recipient.registeredPeerFingerprints.contains(host.fingerprint))
        sender.stopPersonalDiscovery()
        let reloaded = model(host.makeSessionIdentity(), prefs: hostPrefs, role: .mac, mail: mail)
        defer { reloaded.stopPersonalDiscovery(); recipient.stopPersonalDiscovery() }
        mail.active = true
        sync(reloaded)
        try await until("restarted Mac publishes the pending withdrawal") { mail.noticesBySlot[valid.slot] != nil }
        sync(recipient)
        try await until("offline recipient removes only the withdrawn registration") { mail.consumed.contains(valid.slot) }
        XCTAssertEqual(recipient.registeredPeerFingerprints, [other.fingerprint])
        XCTAssertTrue(recipient.hasSharedCloudConnection)
        XCTAssertThrowsError(try phone.pair(with: host.pairingCode, pairingRevision: valid.slot.revision))
        let next = UUID()
        try phone.pair(with: host.pairingCode, pairingRevision: next)
        try host.pair(with: phone.pairingCode, pairingRevision: next)
        mail.injected = [valid]
        let reads = mail.reads
        sync(recipient)
        try await until("fresh registration ignores old signed withdrawal") { mail.reads > reads }
        XCTAssertTrue(recipient.registeredPeerFingerprints.contains(host.fingerprint))
    }

    func testMemberCanWithdrawAndThirdPartyCannotImpersonateEitherEndpoint() async throws {
        let (mail, host, hostPrefs, phone, phonePrefs, other) = try fixture()
        let owner = model(host, prefs: hostPrefs, role: .mac, mail: mail)
        let member = model(phone, prefs: phonePrefs, role: .phone, mail: mail)
        defer { owner.stopPersonalDiscovery(); member.stopPersonalDiscovery() }
        mail.active = true
        let expected = try phone.signSharedWithdrawal(to: host.fingerprint, owner: host.fingerprint)
        try other.pair(with: host.pairingCode, pairingRevision: expected.slot.revision)
        let forged = try other.signSharedWithdrawal(to: host.fingerprint, owner: host.fingerprint)
        let wrongScope = try phone.signSharedWithdrawal(to: host.fingerprint, owner: other.fingerprint)
        mail.injected = [SharedPairingWithdrawal(slot: expected.slot, signature: forged.signature),
                         SharedPairingWithdrawal(slot: expected.slot, signature: wrongScope.signature)]
        sync(owner)
        try await until("invalid signatures checked") { mail.reads >= 2 }
        XCTAssertTrue(owner.registeredPeerFingerprints.contains(phone.fingerprint))
        mail.injected = []
        sync(member)
        await member.unregisterDevice(host.fingerprint)
        try await until("owner confirms withdrawal by the registered member") { mail.consumed.contains(expected.slot) }
        XCTAssertEqual(owner.registeredPeerFingerprints, [other.fingerprint])
    }

    func testAccountChangeDiscardsDelayedWithdrawalFromPreviouslyAcceptedShare() async throws {
        let (mail, host, _, phone, prefs, _) = try fixture()
        let recipient = model(phone, prefs: prefs, role: .phone, mail: mail)
        defer { recipient.stopPersonalDiscovery() }
        let valid = try host.signSharedWithdrawal(to: phone.fingerprint, owner: host.fingerprint)
        mail.injected = [valid]
        mail.active = true
        var resume: CheckedContinuation<Void, Never>?
        mail.blocker = { await withCheckedContinuation { resume = $0 } }
        sync(recipient)
        try await until("read has reached the previous account's share") { resume != nil }
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        try await until("previous account's share disabled") { !recipient.hasSharedCloudConnection }
        resume?.resume()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(recipient.registeredPeerFingerprints.contains(host.fingerprint))
        XCTAssertTrue(mail.consumed.isEmpty)

        // Accepting the same owner's share under another local Apple Account does not transfer the old binding.
        let newAccount = ["ownerFingerprint": host.fingerprint, "isOwner": false, "zoneOwnerName": "owner-account",
                          "accountName": "different-member-account"] as [String: Any]
        prefs.set(try JSONSerialization.data(withJSONObject: newAccount), forKey: SessionModel.Role.phone.cloudLocationKey)
        let reloaded = model(phone, prefs: prefs, role: .phone, mail: mail)
        defer { reloaded.stopPersonalDiscovery() }
        mail.blocker = nil
        sync(reloaded)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(reloaded.registeredPeerFingerprints.contains(host.fingerprint))
        XCTAssertTrue(mail.consumed.isEmpty)
    }
}
