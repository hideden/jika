import CloudKit
import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class PersonalPairingTests: XCTestCase {
    func testDirectoryRemovalPreservesOtherEntriesWithTheSameNameAndTheirUnknownFields() throws {
        let store = CloudPersonalDeviceDirectory()
        let record = CKRecord(recordType: "JikaDeviceDirectory")
        let first = String(repeating: "1", count: 32)
        let second = String(repeating: "2", count: 32)
        let rows: [[String: Any]] = [
            ["id": first, "name": "Mac", "kind": "mac"],
            ["id": second, "name": "Mac", "kind": "mac", "futureField": ["detail": "preserved"]]
        ]
        record["payload"] = try JSONSerialization.data(withJSONObject: rows)
        record["otherField"] = "preserved"

        let removal = try store.removeDevice(fingerprint: first, from: record)
        XCTAssertTrue(removal.changed)
        XCTAssertEqual(removal.devices.map(\.id), [second])
        let updated = try XCTUnwrap(record["payload"] as? Data)
        let remaining = try XCTUnwrap(JSONSerialization.jsonObject(with: updated) as? [[String: Any]])
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?["futureField"] as? [String: String], ["detail": "preserved"])
        XCTAssertEqual(record["otherField"] as? String, "preserved")

        let retry = try store.removeDevice(fingerprint: first, from: record)
        XCTAssertFalse(retry.changed)
        XCTAssertEqual(retry.devices, removal.devices)
        XCTAssertEqual(record["payload"] as? Data, updated)
        XCTAssertTrue(try store.removeDevice(fingerprint: second, from: record).devices.isEmpty)
    }

    func testDirectoryRemovalLeavesMalformedRosterUntouched() throws {
        let record = CKRecord(recordType: "JikaDeviceDirectory")
        let malformed = Data("{}".utf8)
        record["payload"] = malformed
        let store = CloudPersonalDeviceDirectory()
        XCTAssertThrowsError(try store.removeDevice(fingerprint: String(repeating: "F", count: 32), from: record))
        XCTAssertEqual(record["payload"] as? Data, malformed)
    }

    func testDeviceDisplayNameCanBeSavedAndResetWithoutSplittingCharacters() {
        let preferences = InMemoryPersonalPreferences()
        DeviceDisplayName.save("  René’s Duo\n  ", in: preferences)
        XCTAssertEqual(DeviceDisplayName.customName(in: preferences), "René’s Duo")
        let longName = String(repeating: "€", count: 31) + "🍎"
        DeviceDisplayName.save(longName, in: preferences)
        XCTAssertEqual(DeviceDisplayName.customName(in: preferences), String(repeating: "€", count: 31))
        DeviceDisplayName.save("  ", in: preferences)
        XCTAssertNil(DeviceDisplayName.customName(in: preferences))
        XCTAssertNil(preferences.object(forKey: DeviceDisplayName.preferenceKey))
    }

    func testPersonalDiscoveryChecksRetiredInvitationsAgainWhenAccountChanges() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, _) = try makePeers(directory: directory)
        defer { mac.stopPersonalDiscovery() }
        mac.startPersonalDiscovery(deviceName: "Mac")
        try await waitFor("the first account's invitation scan") { directory.retirementChecks == 1 }
        mac.refreshPersonalDevices()
        try await waitFor("device discovery after the invitation scan") { directory.isRegistered(mac.ownFingerprint) }
        XCTAssertEqual(directory.retirementChecks, 1)
        mac.personalAccountDidChange()
        try await waitFor("the new account's invitation scan") { directory.retirementChecks == 2 }
    }

    func testDiscoversMacByDeviceIDAndRequiresSeparateApprovals() async throws {
        try await exercisePersonalRegistration(exchangeEnabled: true)
    }

    func testPersonalRegistrationWorksWithExchangeServerAndPushDisabled() async throws {
        try await exercisePersonalRegistration(exchangeEnabled: false)
    }

    private func exercisePersonalRegistration(exchangeEnabled: Bool) async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        defer { stop(mac, phone) }
        if !exchangeEnabled {
            for model in [mac, phone] {
                ConnectionRoute.signaling.setEnabled(false, in: model.cloudPreferences)
                ConnectionRoute.apns.setEnabled(false, in: model.cloudPreferences)
                model.connectionRoutesDidChange()
                XCTAssertFalse(model.canRegisterByHandshake)
            }
        }
        var incomingPrompts = 0
        mac.onIncomingPersonalPairing = { incomingPrompts += 1 }
        let sameName = "Shared Mac"
        let otherMac = PersonalDevice(id: String(repeating: "A", count: 32), name: sameName, kind: .mac)
        _ = try await directory.register(otherMac)

        let selected = try await discoverMac(mac, from: phone, named: sameName, in: directory)
        XCTAssertEqual(Set(phone.personalDevices.filter { $0.name == sameName }.map(\.id)),
                       Set([mac.ownFingerprint, otherMac.id]))
        XCTAssertNil(mac.peerFingerprint)
        XCTAssertNil(phone.peerFingerprint)
        XCTAssertNil(phone.personalPairing)

        try await beginPairing(phone: phone, mac: mac, selected: selected)
        XCTAssertEqual(directory.lastTarget, mac.ownFingerprint)
        XCTAssertEqual(incomingPrompts, 1)
        XCTAssertEqual(phone.personalPairing?.peerName, sameName)
        XCTAssertEqual(phone.personalPairing?.isIncoming, false)
        XCTAssertEqual(mac.personalPairing?.isIncoming, true)
        XCTAssertEqual(mac.personalPairing?.peerName, "Pairing test iPhone")
        XCTAssertEqual(phone.personalPairing?.approved, false)
        XCTAssertEqual(mac.personalPairing?.approved, false)
        let code = try XCTUnwrap(phone.personalPairing?.comparisonCode)
        XCTAssertFalse(code.isEmpty)
        XCTAssertEqual(code, mac.personalPairing?.comparisonCode)
        XCTAssertNil(mac.peerFingerprint)
        XCTAssertNil(phone.peerFingerprint)

        phone.confirmPersonalPairing()
        try await waitFor("iPhone’s approval to pin the selected Mac") {
            phone.peerFingerprint == mac.ownFingerprint
        }
        XCTAssertNil(mac.peerFingerprint)
        XCTAssertEqual(directory.approvers, Set([phone.ownFingerprint]))

        mac.confirmPersonalPairing()
        try await waitFor("Mac’s separate approval and removal of the temporary exchange") {
            mac.peerFingerprint == phone.ownFingerprint && directory.pendingCount == 0
        }
        XCTAssertEqual(directory.approvers, Set([mac.ownFingerprint, phone.ownFingerprint]))

        phone.startPersonalDiscovery(deviceName: "René’s Duo")
        try await waitFor("the renamed iPhone to appear under its existing registration") {
            mac.personalDevices.filter { $0.id == phone.ownFingerprint }.map(\.name) == ["René’s Duo"]
        }
        XCTAssertEqual(mac.registeredPeerFingerprints, [phone.ownFingerprint])
        #if os(macOS)
        XCTAssertEqual(mac.terminalPeople.flatMap(\.devices).first { $0.id == phone.ownFingerprint }?.name, "René’s Duo")
        #endif
    }

    func testApprovingASecondDevicePreservesTheFirstRegistration() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, firstPhone) = try makePeers(directory: directory)
        let (_, secondPhone) = try makePeers(directory: directory)
        defer {
            stop(mac, firstPhone)
            secondPhone.stopPersonalDiscovery()
        }
        for phone in [firstPhone, secondPhone] {
            let selected = try await discoverMac(mac, from: phone, named: "MacBook", in: directory)
            try await beginPairing(phone: phone, mac: mac, selected: selected)
            phone.confirmPersonalPairing()
            try await waitFor("phone approval") { phone.peerFingerprint == mac.ownFingerprint }
            mac.confirmPersonalPairing()
            try await waitFor("Mac approval") {
                mac.registeredPeerFingerprints.contains(phone.ownFingerprint) && mac.personalPairing == nil
            }
        }
        XCTAssertEqual(Set(mac.registeredPeerFingerprints), Set([firstPhone.ownFingerprint, secondPhone.ownFingerprint]))
        #if os(macOS)
        let person = try XCTUnwrap(mac.terminalPeople.first)
        XCTAssertEqual(mac.terminalPeople.count, 1)
        XCTAssertEqual(person.name, L("person.me"))
        XCTAssertFalse(person.terminalAllowed)
        XCTAssertEqual(Set(person.devices.map(\.id)), Set(mac.registeredPeerFingerprints))
        for peer in mac.registeredPeerFingerprints {
            XCTAssertEqual(mac.receiverServices(for: peer), ReceiverServices())
            XCTAssertFalse(mac.browserAllowed(for: peer))
            XCTAssertNil(mac.sharedFolder(for: peer))
        }
        #endif
    }

    func testCancellingAnExchangeDoesNotPinEitherDevice() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        defer { stop(mac, phone) }

        let selected = try await discoverMac(mac, from: phone, named: "Pairing test Mac", in: directory)
        try await beginPairing(phone: phone, mac: mac, selected: selected)
        phone.cancelPersonalPairing()

        try await waitFor("cancellation to remove the exchange and close both prompts") {
            directory.pendingCount == 0 && mac.personalPairing == nil && phone.personalPairing == nil
        }
        XCTAssertTrue(directory.approvers.isEmpty)
        XCTAssertNil(mac.peerFingerprint)
        XCTAssertNil(phone.peerFingerprint)
    }

    func testForgettingOneOfflinePhoneRestoresFreshPairingOnBothDevices() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        let (_, otherPhone) = try makePeers(directory: directory)
        defer {
            stop(mac, phone)
            otherPhone.stopPersonalDiscovery()
        }
        for source in [phone, otherPhone] {
            let target = try await discoverMac(mac, from: source, named: "MacBook", in: directory)
            try await beginPairing(phone: source, mac: mac, selected: target)
            source.confirmPersonalPairing()
            try await waitFor("first approval") { source.personalPairing?.approved == true }
            mac.confirmPersonalPairing()
            try await waitFor("exchange completion") { mac.personalPairing == nil && source.personalPairing == nil }
        }
        phone.stopPersonalDiscovery()
        await mac.unregisterDevice(phone.ownFingerprint)
        XCTAssertEqual(mac.registeredPeerFingerprints, [otherPhone.ownFingerprint])
        XCTAssertEqual(mac.peerFingerprint, otherPhone.ownFingerprint)
        let revoked = try XCTUnwrap(mac.personalPairingRevocations[phone.ownFingerprint])
        XCTAssertEqual(phone.registeredPeerFingerprints, [mac.ownFingerprint])

        phone.startPersonalDiscovery(deviceName: "iPhone")
        try await waitFor("the offline phone to observe the withdrawal") { phone.registeredPeerFingerprints.isEmpty }
        XCTAssertEqual(otherPhone.registeredPeerFingerprints, [mac.ownFingerprint])
        let visibleMac = try XCTUnwrap(phone.personalDevices.first { $0.id == mac.ownFingerprint })
        try await beginPairing(phone: phone, mac: mac, selected: visibleMac)
        XCTAssertFalse(mac.registeredPeerFingerprints.contains(phone.ownFingerprint))
        phone.confirmPersonalPairing()
        try await waitFor("renewed phone approval") { phone.personalPairing?.approved == true }
        mac.confirmPersonalPairing()
        try await waitFor("renewed Mac approval") { mac.registeredPeerFingerprints.contains(phone.ownFingerprint) }
        await phone.applyPersonalRevocation(revoked, from: mac.ownFingerprint)
        XCTAssertEqual(phone.registeredPeerFingerprints, [mac.ownFingerprint])
        XCTAssertNil(try mac.personalPairingRevocations[phone.ownFingerprint])
    }

    func testResetPairingsForgetsEachRegisteredKeyAndPreservesOwnIdentity() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        let (_, otherPhone) = try makePeers(directory: directory)
        let originalCode = mac.ownCode
        let phones = [phone, otherPhone]
        for peer in phones { try mac.savePairingCode(peer.ownCode) }
        let connections = OutgoingConnections(setup: mac)
        await connections.resetPairings()
        XCTAssertTrue(mac.registeredPeerFingerprints.isEmpty)
        XCTAssertEqual(try Set(mac.personalPairingRevocations.keys), Set(phones.map(\.ownFingerprint)))
        XCTAssertEqual(mac.ownCode, originalCode)
        await connections.resetPairings()
        XCTAssertTrue(mac.registeredPeerFingerprints.isEmpty)
    }

    func testResetPairingsReportsUnreadableRegistryAndCanRetry() async throws {
        let directory = InMemoryPersonalDirectory(), preferences = InMemoryPersonalPreferences()
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let identity = try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: PairingTestSignalStore(),
                                 cloudPreferences: preferences, personalDirectoryFactory: { directory })
        let (_, phone) = try makePeers(directory: directory)
        try model.savePairingCode(phone.ownCode)
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        let stored = try identity.trustStore.read(account: "registeredPeers", initial: { Data() })
        _ = try identity.trustStore.update(account: "registeredPeers", initial: { Data() }) { _ in Data([0xff]) }
        XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
        let failures = await connections.resetPairings()
        XCTAssertFalse(failures.isEmpty)
        _ = try identity.trustStore.update(account: "registeredPeers", initial: { Data() }) { _ in stored }
        XCTAssertEqual(try model.registeredPeersForRemoval(), [phone.ownFingerprint])
        let retryFailures = await connections.resetPairings()
        XCTAssertTrue(retryFailures.isEmpty)
        XCTAssertTrue(try model.registeredPeersForRemoval().isEmpty)
    }

    func testAKeyForADifferentDeviceCannotBeApproved() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        defer { stop(mac, phone) }

        let selected = try await discoverMac(mac, from: phone, named: "Pairing test Mac", in: directory)
        directory.substitutedTargetCode = phone.ownCode
        phone.startPersonalPairing(with: selected)
        try await waitFor("the iPhone to reject a key that does not match the selected Mac") {
            phone.personalDeviceStatus == PersonalDeviceDirectoryError.invalidExchange.localizedDescription
        }

        XCTAssertNil(phone.personalPairing?.comparisonCode)
        XCTAssertNil(mac.personalPairing?.comparisonCode)
        phone.confirmPersonalPairing()
        mac.confirmPersonalPairing()
        XCTAssertTrue(directory.approvers.isEmpty)
        XCTAssertNil(phone.peerFingerprint)
        XCTAssertNil(mac.peerFingerprint)
    }

    func testRequestReplacesAStoredExchangeThatUsesAnotherID() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        defer { stop(mac, phone) }

        let selected = try await discoverMac(mac, from: phone, named: "Pairing test Mac", in: directory)
        let planted = UUID()
        _ = try await directory.beginExchange(id: planted, source: phone.ownFingerprint, target: mac.ownFingerprint,
                                              sourceCode: phone.ownCode)
        try await waitFor("the Mac to answer the stored exchange") {
            mac.personalDiscovery.exchange?.id == planted && mac.personalPairing?.comparisonCode != nil
        }
        let plantedCode = try XCTUnwrap(mac.personalPairing?.comparisonCode)

        phone.startPersonalPairing(with: selected)
        try await waitFor("both devices to show the iPhone's own request") {
            guard let shown = phone.personalDiscovery.exchange?.id, shown == mac.personalDiscovery.exchange?.id,
                  let code = phone.personalPairing?.comparisonCode else { return false }
            return code == mac.personalPairing?.comparisonCode
        }
        XCTAssertNotEqual(phone.personalDiscovery.exchange?.id, planted)
        XCTAssertNotEqual(phone.personalPairing?.comparisonCode, plantedCode)
        XCTAssertEqual(directory.pendingCount, 1)
    }

    func testAnExchangeIDTheRequesterDidNotChooseIsRejected() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        defer { stop(mac, phone) }

        let selected = try await discoverMac(mac, from: phone, named: "Pairing test Mac", in: directory)
        // Without its poll, the iPhone keeps showing the outcome of the request.
        phone.stopPersonalDiscovery()
        directory.substitutedExchangeID = UUID()
        phone.startPersonalPairing(with: selected)
        XCTAssertTrue(phone.personalDiscoveryBusy)
        try await waitFor("the iPhone's request to finish") { !phone.personalDiscoveryBusy }

        XCTAssertEqual(phone.personalDeviceStatus, PersonalDeviceDirectoryError.invalidExchange.localizedDescription)
        XCTAssertNil(phone.personalPairing)
        XCTAssertNil(phone.personalDiscovery.exchange)
        phone.confirmPersonalPairing()
        XCTAssertTrue(directory.approvers.isEmpty)
        XCTAssertNil(phone.peerFingerprint)
    }

    func testRegistrationDeadlineBeyondLifetimeAndClockSkewIsNotHonored() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(CloudPersonalDeviceDirectory.exceedsLifetime(now.addingTimeInterval(-1), now: now))
        XCTAssertFalse(CloudPersonalDeviceDirectory.exceedsLifetime(now.addingTimeInterval(5 * 60 + 60), now: now))
        XCTAssertTrue(CloudPersonalDeviceDirectory.exceedsLifetime(now.addingTimeInterval(5 * 60 + 61), now: now))
        XCTAssertTrue(CloudPersonalDeviceDirectory.exceedsLifetime(now.addingTimeInterval(3 * 24 * 60 * 60), now: now))
    }

    func testUnreadableLocalTrustPreservesPublishedRevocations() async throws {
        let directory = InMemoryPersonalDirectory(), preferences = InMemoryPersonalPreferences()
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let identity = try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: PairingTestSignalStore(),
                                 cloudPreferences: preferences, personalDirectoryFactory: { directory })
        defer { model.stopPersonalDiscovery() }
        let device = PersonalDevice(id: identity.fingerprint, name: "Old name", kind: .mac,
                                    revokedPairings: [String(repeating: "A", count: 32): UUID()])
        _ = try await directory.register(device)
        _ = try identity.trustStore.update(account: "registeredPeers", initial: { Data() }) { _ in Data([0xff]) }
        model.startPersonalDiscovery(deviceName: "New name")
        try await waitFor("a protected registry read error") { model.personalDeviceStatus != nil }
        let roster = try await directory.devices()
        XCTAssertEqual(roster, [device])
    }

    private func makePeers(directory: InMemoryPersonalDirectory) throws -> (SessionModel, SessionModel) {
        func makePeer(_ role: SessionModel.Role) throws -> SessionModel {
            let preferences = InMemoryPersonalPreferences()
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation +
                Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            let identity = try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
            return SessionModel(role: role, identityProvider: { identity }, cloudStore: PairingTestSignalStore(),
                                cloudPollInterval: .milliseconds(35),
                                cloudPreferences: preferences, personalDirectoryFactory: { directory })
        }
        return (try makePeer(.mac), try makePeer(.phone))
    }

    func testDisabledCloudDiscoveryWaitsUntilEnabledAndClosesAPendingPairing() async throws {
        let directory = InMemoryPersonalDirectory()
        let (mac, phone) = try makePeers(directory: directory)
        defer { stop(mac, phone) }
        ConnectionRoute.icloud.setEnabled(false, in: phone.cloudPreferences)
        phone.startPersonalDiscovery(deviceName: "iPhone")
        XCTAssertNil(phone.personalDiscovery.store)
        XCTAssertFalse(directory.isRegistered(phone.ownFingerprint))
        ConnectionRoute.icloud.setEnabled(true, in: phone.cloudPreferences)
        phone.connectionRoutesDidChange()
        try await waitFor("iPhone discovery resumed") { directory.isRegistered(phone.ownFingerprint) }
        let target = try await discoverMac(mac, from: phone, named: "Mac", in: directory)
        try await beginPairing(phone: phone, mac: mac, selected: target)
        ConnectionRoute.icloud.setEnabled(false, in: phone.cloudPreferences)
        phone.connectionRoutesDidChange()
        XCTAssertNil(phone.personalPairing)
        XCTAssertNil(phone.personalDiscovery.store)
        XCTAssertTrue(phone.personalDevices.isEmpty)
        phone.confirmPersonalPairing()
        XCTAssertTrue(phone.registeredPeerFingerprints.isEmpty)
    }

    private func stop(_ mac: SessionModel, _ phone: SessionModel) {
        mac.stopPersonalDiscovery()
        mac.stopCloudListening()
        phone.stopPersonalDiscovery()
    }

    private func discoverMac(_ mac: SessionModel, from phone: SessionModel, named name: String,
                             in directory: InMemoryPersonalDirectory) async throws -> PersonalDevice {
        mac.startPersonalDiscovery(deviceName: name)
        phone.startPersonalDiscovery(deviceName: "Pairing test iPhone")
        try await waitFor("Mac registration") { directory.isRegistered(mac.ownFingerprint) }
        phone.refreshPersonalDevices()
        try await waitFor("the Mac to appear on the iPhone") {
            phone.personalDevices.contains { $0.id == mac.ownFingerprint }
        }
        return try XCTUnwrap(phone.personalDevices.first { $0.id == mac.ownFingerprint })
    }

    private func beginPairing(phone: SessionModel, mac: SessionModel, selected: PersonalDevice) async throws {
        phone.startPersonalPairing(with: selected)
        try await waitFor("the comparison code on both devices") {
            phone.personalPairing?.comparisonCode != nil && mac.personalPairing?.comparisonCode != nil
        }
    }

    private func waitFor(_ description: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw WaitFailure(description: description) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private struct WaitFailure: LocalizedError {
        let description: String
        var errorDescription: String? { "Timed out waiting for \(description)." }
    }
}

@MainActor
private final class PairingTestSignalStore: CloudSignalStore {
    func checkAccount() async throws {}
    func confirmsSameAppleAccount() async throws -> Bool { true }
    func fetch(pair: String) async throws -> CloudSignal? { nil }
    func putOffer(_ offer: CloudSignal, pair: String) async throws { XCTFail("Pairing must not send an Offer.") }
    func putAnswer(_ token: String, for attempt: UUID, pair: String) async throws { XCTFail("Pairing must not send an Answer.") }
    func clear(attempt: UUID, pair: String) async throws {}
}

private final class InMemoryPersonalPreferences: UserDefaults {
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func removeObject(forKey defaultName: String) { values.removeValue(forKey: defaultName) }
}

@MainActor
final class InMemoryPersonalDirectory: PersonalDeviceDirectoryStore {
    private(set) var retirementChecks = 0

    func retireLegacyShares() async throws -> Bool {
        retirementChecks += 1
        return true
    }

    private struct Entry {
        let id: UUID
        let source: String
        let target: String
        let sourceCode: String
        var targetCode: String?
        let expiresAt = Date().addingTimeInterval(90)
        var sourceApproved = false
        var targetApproved = false

        var exchange: PersonalDeviceExchange {
            PersonalDeviceExchange(id: id, source: source, target: target, sourceCode: sourceCode,
                                   targetCode: targetCode, expiresAt: expiresAt,
                                   sourceApproved: sourceApproved, targetApproved: targetApproved)
        }
    }

    private var registered: [String: PersonalDevice] = [:]
    private var pending: [String: Entry] = [:]
    private var completions: [UUID: (source: String, target: String)] = [:]
    var substitutedTargetCode: String?
    var substitutedExchangeID: UUID?
    var beforeRegister: (() async throws -> Void)?
    private(set) var lastTarget: String?
    private(set) var approvers = Set<String>()
    var pendingCount: Int { pending.count }
    func isRegistered(_ fingerprint: String) -> Bool { registered[fingerprint] != nil }

    func register(_ device: PersonalDevice) async throws -> [PersonalDevice] {
        try await beforeRegister?()
        registered[device.id] = device
        return try await devices()
    }

    func devices() async throws -> [PersonalDevice] {
        registered.values.sorted { $0.id < $1.id }
    }

    func beginExchange(id: UUID, source: String, target: String, sourceCode: String) async throws -> PersonalDeviceExchange {
        if let entry = pending[target] {
            guard entry.source == source else { throw CocoaError(.fileWriteFileExists) }
            if entry.id == id { return entry.exchange }
        }
        let entry = Entry(id: substitutedExchangeID ?? id, source: source, target: target, sourceCode: sourceCode)
        pending[target] = entry
        lastTarget = target
        return entry.exchange
    }

    func pendingExchange(target: String) async throws -> PersonalDeviceExchange? {
        pending[target]?.exchange
    }

    func respond(to exchange: PersonalDeviceExchange, targetCode: String) async throws -> PersonalDeviceExchange {
        guard var entry = pending[exchange.target], entry.id == exchange.id else { throw CocoaError(.fileNoSuchFile) }
        entry.targetCode = substitutedTargetCode ?? targetCode
        pending[entry.target] = entry
        return entry.exchange
    }

    func acknowledge(_ exchange: PersonalDeviceExchange, by fingerprint: String) async throws -> PersonalDeviceExchange {
        guard fingerprint == exchange.source || fingerprint == exchange.target else { throw CocoaError(.fileWriteNoPermission) }
        if let completed = completions[exchange.id], completed.source == exchange.source, completed.target == exchange.target {
            return PersonalDeviceExchange(id: exchange.id, source: exchange.source, target: exchange.target,
                                          sourceCode: exchange.sourceCode, targetCode: exchange.targetCode,
                                          expiresAt: exchange.expiresAt, sourceApproved: true, targetApproved: true)
        }
        guard var entry = pending[exchange.target], entry.id == exchange.id, entry.targetCode != nil else {
            throw CocoaError(.fileNoSuchFile)
        }
        if fingerprint == entry.source { entry.sourceApproved = true }
        if fingerprint == entry.target { entry.targetApproved = true }
        approvers.insert(fingerprint)
        if entry.sourceApproved && entry.targetApproved {
            completions[entry.id] = (entry.source, entry.target)
            pending.removeValue(forKey: entry.target)
        } else {
            pending[entry.target] = entry
        }
        return entry.exchange
    }

    func cancel(_ exchange: PersonalDeviceExchange, by fingerprint: String) async throws {
        guard let entry = pending[exchange.target], entry.id == exchange.id,
              fingerprint == entry.source || fingerprint == entry.target else { return }
        pending.removeValue(forKey: entry.target)
    }
}
