import Combine
import CryptoKit
import Security
import XCTest
@testable import JIKA

@MainActor
final class OutgoingConnectionsTests: XCTestCase {
    func testPairedMacCanRetryLANWithAllOtherRoutesOffAndNoCachedInterfaces() async throws {
        let (phone, prefs) = try device(), (mac, _) = try device()
        try phone.pair(with: mac.pairingCode, handshakeDirection: .outgoing)
        for route in ConnectionRoute.allCases { route.setEnabled(route == .lan, in: prefs) }
        let store = TestCloudMailbox()
        store.check = { XCTFail("A LAN check must not contact iCloud") }
        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: store,
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        var checks = 0, attempts = 0, allowed = false
        let discovery = OutgoingConnections.LocalDiscovery(availableRoutes: { allowed ? [.sameNetwork] : [] },
            connect: { link, route in
                XCTAssertTrue(allowed)
                XCTAssertEqual(route, .sameNetwork)
                XCTAssertEqual(link.id, mac.fingerprint)
                attempts += 1
                throw URLError(.cannotFindHost)
            }, refreshLAN: {
                checks += 1
                // A permitted network becomes available only on the third, user-initiated check.
                allowed = checks == 3
            })
        let home = OutgoingConnections(setup: setup, localDiscovery: discovery)
        func check(_ expectedError: String) async throws {
            XCTAssertTrue(home.canCheckLAN)
            XCTAssertTrue(home.canConnect(to: mac.fingerprint))
            XCTAssertEqual(home.visibleTargets.filter(\.registered).map(\.id), [mac.fingerprint])
            let link = try XCTUnwrap(home.connect(to: mac.fingerprint))
            let until = ContinuousClock.now + .seconds(3)
            while home.isStartingConnection(to: mac.fingerprint), ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(home.isStartingConnection(to: mac.fingerprint))
            XCTAssertEqual(link.model.error, expectedError)
            XCTAssertEqual(link.model.phase, .ended)
            XCTAssertEqual(setup.registeredPeerFingerprints, [mac.fingerprint])
        }
        XCTAssertEqual(setup.routeState(.lan, for: mac.fingerprint), .needsNetwork)
        try await check(L("connection.lan.needs.network"))
        XCTAssertEqual(attempts, 0)
        var rules = LANConnectionRules.load(from: prefs)
        XCTAssertTrue(rules.addSSID("test-network"))
        rules.save(in: prefs)
        XCTAssertEqual(setup.routeState(.lan, for: mac.fingerprint), .checkOnConnect)
        try await check(L("connection.lan.not.allowed"))
        XCTAssertEqual(attempts, 0)
        try await check(URLError(.cannotFindHost).localizedDescription)
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(setup.routeState(.lan, for: mac.fingerprint, localRoutes: home.availableLocalRoutes), .allowed)
        ConnectionRoute.lan.setEnabled(false, in: prefs)
        XCTAssertFalse(home.canCheckLAN)
        XCTAssertFalse(home.canConnect(to: mac.fingerprint))
        XCTAssertNil(home.connect(to: mac.fingerprint))
        XCTAssertEqual(setup.routeState(.lan, for: mac.fingerprint), .off)
        XCTAssertEqual(setup.inactiveRouteLabel(for: mac.fingerprint), L("peer.routes.none"))
        ConnectionRoute.apns.setEnabled(true, in: prefs)
        XCTAssertEqual(setup.inactiveRouteLabel(for: mac.fingerprint), L("peer.routes.push.not.set"))
        XCTAssertEqual(setup.routeState(.apns, for: mac.fingerprint), .notSetUp)
        await home.disconnect(mac.fingerprint)
    }

    func testLeavingRestoredPeerBeforeRouteAppearsCancelsReconnect() async throws {
        let (phone, preferences) = try device()
        ConnectionRoute.lan.setEnabled(true, in: preferences)
        let (mac, _) = try device()
        try phone.pair(with: mac.pairingCode)
        let target = ViewerResumeTarget(fingerprint: mac.fingerprint, tool: .screen, source: Date(),
                                        terminalTabID: nil, connectionID: UUID())
        preferences.set(try JSONEncoder().encode(target), forKey: "viewer.visibleRegisteredTool.v1")
        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        var routeAttempts = 0
        let refreshing = expectation(description: "LAN lookup started")
        var finishRefresh: CheckedContinuation<Void, Never>?
        let discovery = OutgoingConnections.LocalDiscovery(availableRoutes: { [.sameNetwork] }, connect: { _, _ in
            routeAttempts += 1
            return false
        }, refreshLAN: {
            await withCheckedContinuation { continuation in
                finishRefresh = continuation
                refreshing.fulfill()
            }
        })
        let home = OutgoingConnections(setup: setup, localDiscovery: discovery, resumePreferences: preferences)
        XCTAssertEqual(home.restoreVisibleTool(), target)
        XCTAssertEqual(home.retryingVisibleToolFor, mac.fingerprint)
        await fulfillment(of: [refreshing], timeout: 2)
        home.forgetVisibleTool(for: mac.fingerprint)
        finishRefresh?.resume()
        XCTAssertNil(home.retryingVisibleToolFor)
        let deadline = ContinuousClock.now + .seconds(2)
        while home.startingLocalRoute(mac.fingerprint) != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(home.startingLocalRoute(mac.fingerprint))
        XCTAssertEqual(routeAttempts, 0)
        let relaunched = OutgoingConnections(setup: setup, localDiscovery: discovery, resumePreferences: preferences)
        XCTAssertNil(relaunched.restoreVisibleTool())
    }

    func testDeviceKeysUnreadableAtLaunchAreReloadedOnceTheyCanBeRead() throws {
        let (phone, preferences) = try device()
        let (mac, _) = try device()
        try phone.pair(with: mac.pairingCode)
        var locked = true, reads = 0
        let setup = SessionModel(role: .phone, identityProvider: {
            reads += 1
            if locked { throw PairingError.keychain(errSecInteractionNotAllowed) }
            return phone
        }, cloudStore: TestCloudMailbox(), cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        XCTAssertNotNil(setup.identityError)
        XCTAssertTrue(setup.ownFingerprint.isEmpty)
        XCTAssertTrue(setup.registeredPeerFingerprints.isEmpty)

        setup.reloadIdentityIfUnavailable()
        XCTAssertNotNil(setup.identityError)
        XCTAssertEqual(reads, 2)

        locked = false
        setup.reloadIdentityIfUnavailable()
        XCTAssertNil(setup.identityError)
        XCTAssertEqual(setup.ownFingerprint, phone.fingerprint)
        XCTAssertEqual(setup.registeredPeerFingerprints, [mac.fingerprint])
        XCTAssertEqual(setup.peerFingerprint, mac.fingerprint)
        XCTAssertEqual(reads, 3)

        // A loaded identity is not read again.
        setup.reloadIdentityIfUnavailable()
        XCTAssertEqual(reads, 3)
    }

    func testHotspotPreferenceDefaultsOnForEachDeviceAndKeepsAnExplicitOptOut() throws {
        let (_, first) = try device()
        let (_, second) = try device()
        XCTAssertTrue(HotspotDirectConnectionPreference.isEnabled(in: first))
        first.set(false, forKey: HotspotDirectConnectionPreference.key)
        XCTAssertFalse(HotspotDirectConnectionPreference.isEnabled(in: first))
        XCTAssertTrue(HotspotDirectConnectionPreference.isEnabled(in: second))
    }

    func testDisabledRoutesStayUnavailableWithCachedPeersAndLiveInterfaces() throws {
        let (phone, preferences) = try device(), (mac, _) = try device()
        let defaults = Set(ConnectionRoute.allCases.filter { $0.isEnabled(in: preferences) })
        XCTAssertEqual(defaults, [.icloud, .apns, .guest, .hotspot])
        try phone.pair(with: mac.pairingCode)
        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        setup.personalDevices = [PersonalDevice(id: mac.fingerprint, name: "Host", kind: .mac)]
        let home = OutgoingConnections(setup: setup, localDiscovery: .init(availableRoutes: { [.hotspot, .sameNetwork] },
            connect: { _, _ in XCTFail("Disabled direct route"); return false }, shouldRecheckLAN: { true }))
        XCTAssertEqual(home.availableLocalRoutes, [.hotspot])
        for route in ConnectionRoute.allCases { route.setEnabled(false, in: preferences) }
        XCTAssertTrue(home.availableLocalRoutes.isEmpty)
        XCTAssertNil(home.connect(to: mac.fingerprint))
        XCTAssertNil(home.connectUsingCloud(to: mac.fingerprint))
        XCTAssertNil(home.connectUsingPush(to: mac.fingerprint))
        XCTAssertFalse(home.canRegister)
        XCTAssertEqual(setup.registeredPeerFingerprints, [mac.fingerprint])
        ConnectionRoute.lan.setEnabled(true, in: preferences)
        XCTAssertEqual(home.availableLocalRoutes, [.sameNetwork])
        XCTAssertTrue(home.visibleTargets.contains { $0.id == mac.fingerprint })
    }

    func testRegisteredPeerWithOnlyAHotspotRouteIsAvailableUntilBridgeDisappears() async throws {
        let (phone, preferences) = try device()
        let (mac, _) = try device()
        try phone.pair(with: mac.pairingCode)
        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        var bridgeAvailable = true
        let discoveryError = URLError(.cannotFindHost)
        let home = OutgoingConnections(setup: setup, localDiscovery: .init(availableRoutes: { bridgeAvailable ? [.hotspot] : [] },
                                                                    connect: { _, _ in throw discoveryError }))
        XCTAssertEqual(home.visibleTargets.map(\.id), [mac.fingerprint])
        let link = try XCTUnwrap(home.connect(to: mac.fingerprint))
        let ended = expectation(description: "The failed discovery leaves a retryable local-only link")
        let subscription = link.model.$phase.sink { if $0 == .ended { ended.fulfill() } }
        await fulfillment(of: [ended], timeout: 2)
        subscription.cancel()
        XCTAssertEqual(link.model.error, discoveryError.localizedDescription)
        bridgeAvailable = false
        XCTAssertTrue(home.visibleTargets.isEmpty)
        XCTAssertNil(home.connect(to: mac.fingerprint))
        await home.disconnect(mac.fingerprint)
    }

    func testUpgradeKeepsLocalPairingAndDeviceNameWithoutRestoringAnICloudShare() throws {
        let (identity, preferences) = try device()
        let (mac, _) = try device()
        try identity.pair(with: mac.pairingCode)
        let originalKey = "cloudConnection.v1.phone"
        let share: [String: Any] = ["ownerFingerprint": mac.fingerprint, "isOwner": false, "ownerKind": "mac",
                                    "zoneOwnerName": "fixture-owner", "accountName": "fixture-account"]
        preferences.set(try JSONSerialization.data(withJSONObject: share), forKey: originalKey)
        preferences.set(try JSONSerialization.data(withJSONObject: [share]), forKey: originalKey + ".knownShares")
        preferences.set("Studio Mac", forKey: originalKey + ".deviceName." + mac.fingerprint)

        let setup = SessionModel(role: .phone, identityProvider: { identity }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        let isDev = try XCTUnwrap(Bundle.main.bundleIdentifier).hasSuffix(".dev")
        XCTAssertEqual(PrivateCloudKit.containerIdentifier, isDev ? "iCloud.dev.hideden.jika.dev" : "iCloud.dev.hideden.jika")
        let target = try XCTUnwrap(OutgoingConnections(setup: setup).targets.first { $0.id == mac.fingerprint })
        XCTAssertTrue(target.registered)
        XCTAssertEqual(target.name, "Studio Mac")
        XCTAssertFalse(target.canConnectUsingCloud)
        XCTAssertNil(preferences.object(forKey: originalKey))
        XCTAssertNil(preferences.object(forKey: originalKey + ".knownShares"))
    }

    func testOnlyPersonalDevicesUseICloudAndFormerShareParticipantsCanStillUsePush() async throws {
        let (phone, preferences) = try device()
        let (unknown, _) = try device()
        let (shared, _) = try device()
        let (previousShare, _) = try device()
        let (sharedPhone, _) = try device()
        let (personal, _) = try device()
        for host in [unknown, shared, previousShare, personal] { try phone.pair(with: host.pairingCode) }
        let location: [String: Any] = ["ownerFingerprint": shared.fingerprint, "isOwner": false,
                                       "zoneOwnerName": "fixture-owner", "accountName": "fixture-account"]
        preferences.set(try JSONSerialization.data(withJSONObject: location), forKey: SessionModel.Role.current.legacyCloudShareKey)
        var priorLocation = location
        priorLocation["ownerFingerprint"] = previousShare.fingerprint
        priorLocation["zoneOwnerName"] = "fixture-previous-owner"
        priorLocation["ownerKind"] = "mac"
        let knownSharesKey = SessionModel.Role.current.legacyCloudShareKey + ".knownShares"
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
        setup.personalDevices = [PersonalDevice(id: personal.fingerprint, name: "My Mac", kind: .mac)]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil)

        XCTAssertEqual(Set(home.targets.filter(\.canConnectUsingCloud).map(\.id)),
                       [personal.fingerprint])
        XCTAssertTrue(home.targets.allSatisfy(\.registered))
        XCTAssertEqual(setup.preferredOutgoingSignaling(for: personal.fingerprint), .cloud)
        for mac in [shared, previousShare] {
            XCTAssertTrue(setup.canConnectUsingPush(to: mac.fingerprint))
            XCTAssertEqual(setup.preferredOutgoingSignaling(for: mac.fingerprint), .push)
            XCTAssertNil(home.connectUsingCloud(to: mac.fingerprint))
        }
        XCTAssertNil(home.connect(to: unknown.fingerprint))
        XCTAssertEqual(setup.peerFingerprint, personal.fingerprint)
        XCTAssertNil(home.link(for: unknown.fingerprint))
        XCTAssertFalse(home.targets.contains { $0.id == sharedPhone.fingerprint })
        XCTAssertTrue(setup.selectRegisteredPeer(previousShare.fingerprint))
        setup.forgetPeer()
        XCTAssertNil(preferences.data(forKey: knownSharesKey))
        XCTAssertFalse(home.targets.contains { $0.id == previousShare.fingerprint })
        XCTAssertNil(home.connect(to: previousShare.fingerprint))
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
        let home = OutgoingConnections(setup: setup, localDiscovery: nil)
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
        let home = OutgoingConnections(setup: setup, localDiscovery: nil)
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

    private func device() throws -> (PairingIdentity, UserDefaults) {
        let suite = "JIKA.phone.links.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init), defaults)
    }
}
