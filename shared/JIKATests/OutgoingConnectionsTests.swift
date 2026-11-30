import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class OutgoingConnectionsTests: XCTestCase {
    func testCloudEligibilityDoesNotTreatAnUnknownRegisteredDeviceAsPersonal() async throws {
        let (phone, preferences) = try device()
        let (unknown, _) = try device()
        let (shared, _) = try device()
        let (previousShare, _) = try device()
        let (sharedPhone, _) = try device()
        let (personal, _) = try device()
        for host in [unknown, shared, previousShare, personal] { try phone.pair(with: host.pairingCode) }
        let location: [String: Any] = ["ownerFingerprint": shared.fingerprint, "isOwner": false,
                                       "zoneOwnerName": "fixture-owner", "accountName": "fixture-account"]
        preferences.set(try JSONSerialization.data(withJSONObject: location), forKey: "cloudConnection.v1.\(SessionModel.Role.current == .mac ? "mac" : "phone")")
        var priorLocation = location
        priorLocation["ownerFingerprint"] = previousShare.fingerprint
        priorLocation["zoneOwnerName"] = "fixture-previous-owner"
        priorLocation["ownerKind"] = "mac"
        let knownSharesKey = "cloudConnection.v1.\(SessionModel.Role.current == .mac ? "mac" : "phone").knownShares"
        var phoneLocation = priorLocation
        phoneLocation["ownerKind"] = "phone"
        phoneLocation["ownerFingerprint"] = sharedPhone.fingerprint
        preferences.set(try JSONSerialization.data(withJSONObject: [priorLocation, phoneLocation]), forKey: knownSharesKey)
        let routes = TestPushRoutes()
        let token = String(repeating: "12", count: 32)
        let request = try APNSGateway.phoneQR(identity: phone, token: token, environment: "sandbox")
        for mac in [shared, previousShare, personal] {
            let response = try APNSGateway.acceptPhoneQR(request, identity: mac, token: String(repeating: "34", count: 32),
                                                         environment: "sandbox", gatewayURL: APNSGateway.serviceURL(for: "sandbox"))
            let grant = try APNSGateway.acceptMacQR(XCTUnwrap(response.replyQR), identity: phone, token: token, environment: "sandbox")
            try routes.save(grant.route)
        }
        let setup = SessionModel(role: .current, identityProvider: { phone }, cloudPreferences: preferences,
                                 pushRouteStore: routes)
        setup.personalDevices = [PersonalDevice(id: personal.fingerprint, name: "自分のMac", kind: .mac)]
        let home = OutgoingConnections(setup: setup)

        XCTAssertEqual(Set(home.targets.filter(\.canConnectUsingCloud).map(\.id)),
                       [shared.fingerprint, previousShare.fingerprint, personal.fingerprint])
        XCTAssertTrue(home.targets.allSatisfy(\.registered))
        for mac in [shared, previousShare, personal] {
            XCTAssertTrue(setup.canConnectUsingPush(to: mac.fingerprint))
            XCTAssertEqual(setup.preferredOutgoingSignaling(for: mac.fingerprint), .cloud)
        }
        XCTAssertNil(home.connect(to: unknown.fingerprint))
        XCTAssertEqual(setup.peerFingerprint, personal.fingerprint)
        XCTAssertNil(home.link(for: unknown.fingerprint))
        XCTAssertFalse(home.targets.contains { $0.id == sharedPhone.fingerprint })
        XCTAssertTrue(setup.selectRegisteredPeer(previousShare.fingerprint))
        setup.forgetPeer()
        XCTAssertNotNil(preferences.data(forKey: knownSharesKey))
        let candidate = try XCTUnwrap(home.targets.first { $0.id == previousShare.fingerprint })
        XCTAssertFalse(candidate.registered)
        XCTAssertFalse(candidate.canConnectUsingCloud)
        XCTAssertNil(home.connect(to: previousShare.fingerprint))
        XCTAssertTrue(setup.selectSharedRegistration(candidate.id))
    }

    func testInvalidPushGrantOnlyBlocksPeersWithoutAnICloudRoute() async throws {
        let (phone, preferences) = try device()
        let (mac, _) = try device()
        try phone.pair(with: mac.pairingCode)
        let routes = TestPushRoutes()
        routes.readError = .wrongDevice
        let setup = SessionModel(role: .current, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: routes)
        setup.personalDevices = [PersonalDevice(id: mac.fingerprint, name: "Mac", kind: .mac)]
        setup.useSTUN = false
        let home = OutgoingConnections(setup: setup)
        let link = try XCTUnwrap(home.connect(to: mac.fingerprint))
        XCTAssertTrue(link.model.cloudBusy)
        XCTAssertFalse(link.model.usesPushSignaling)
        await home.disconnect(mac.fingerprint)
        setup.personalDevices = []
        XCTAssertNil(home.connect(to: mac.fingerprint))
        XCTAssertEqual(setup.error, APNSGatewayError.wrongDevice.localizedDescription)
        XCTAssertTrue(home.links.isEmpty)
    }

    func testRegisteredCloudPeersRemainIndependentWhenOneDisconnects() async throws {
        let (phone, preferences) = try device()
        let (firstMac, _) = try device()
        let (secondMac, _) = try device()
        try phone.pair(with: firstMac.pairingCode)
        try phone.pair(with: secondMac.pairingCode)
        let setup = SessionModel(role: .current, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        setup.personalDevices = [
            PersonalDevice(id: firstMac.fingerprint, name: "First Mac", kind: .mac),
            PersonalDevice(id: secondMac.fingerprint, name: "Second Mac", kind: .mac)
        ]
        setup.useSTUN = false
        let home = OutgoingConnections(setup: setup)
        let first = try XCTUnwrap(home.connect(to: firstMac.fingerprint))
        let second = try XCTUnwrap(home.connect(to: secondMac.fingerprint))
        XCTAssertEqual(first.model.peerFingerprint, firstMac.fingerprint)
        XCTAssertEqual(second.model.peerFingerprint, secondMac.fingerprint)
        XCTAssertTrue(home.connect(to: secondMac.fingerprint)?.model === second.model)
        XCTAssertEqual(home.links.count, 2)
        await home.disconnect(firstMac.fingerprint)
        XCTAssertNil(home.link(for: firstMac.fingerprint))
        XCTAssertTrue(home.link(for: secondMac.fingerprint)?.model === second.model)
        await home.disconnect(secondMac.fingerprint)
    }

    func testSharedRegistrationCanStartAfterAPreviousConnectionEnded() async throws {
        let (identity, preferences) = try device()
        let (connectedMac, _) = try device()
        let (inviter, _) = try device()
        try identity.pair(with: connectedMac.pairingCode)
        let key = "cloudConnection.v1.\(SessionModel.Role.current == .mac ? "mac" : "phone").knownShares"
        let invite: [String: Any] = ["ownerFingerprint": inviter.fingerprint, "isOwner": false, "ownerKind": "mac",
                                     "zoneOwnerName": "prior-inviter", "accountName": "fixture-account"]
        preferences.set(try JSONSerialization.data(withJSONObject: [invite]), forKey: key)
        let mailbox = TestCloudMailbox()
        mailbox.check = { throw CloudSignalStoreError.account }
        let setup = SessionModel(identityProvider: { identity }, cloudStore: mailbox, cloudPreferences: preferences)
        let home = OutgoingConnections(setup: setup)
        setup.connectUsingCloud()
        let deadline = ContinuousClock.now + .seconds(3)
        while setup.phase != .ended && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(setup.phase, .ended)
        let target = try XCTUnwrap(home.targets.first(where: { $0.id == inviter.fingerprint }))
        let registration = await home.register(target)
        XCTAssertEqual(registration, .shared)
        XCTAssertTrue(setup.hasSharedCloudConnection)
        XCTAssertFalse(setup.registeredPeerFingerprints.contains(inviter.fingerprint))
    }

    private func device() throws -> (PairingIdentity, UserDefaults) {
        let suite = "JIKA.phone.links.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init), defaults)
    }
}
