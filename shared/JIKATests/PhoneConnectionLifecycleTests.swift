#if os(iOS)
import CryptoKit
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class PhoneConnectionLifecycleTests: XCTestCase {
    private final class Activities {
        var expirations: [PhoneConnectionLifecycle.Expiration] = []
        var ended: [UIBackgroundTaskIdentifier] = []

        func begin(_ expire: @escaping PhoneConnectionLifecycle.Expiration) -> UIBackgroundTaskIdentifier {
            expirations.append(expire)
            return UIBackgroundTaskIdentifier(rawValue: expirations.count)
        }
    }

    private func makeConnections() -> OutgoingConnections {
        OutgoingConnections(setup: SessionModel(role: .phone, identityProvider: { throw CocoaError(.featureUnsupported) },
                                                cloudStore: TestCloudMailbox(), pushRouteStore: TestPushRoutes()))
    }

    private func prepareViewer(_ guest: OutgoingGuest) async throws {
        if guest.method == .qr {
            let invitation = try GuestIdentity.Host().invitation
            await guest.model.receive(invitation.token, source: .directCamera, stunURL: nil)
        } else {
            await guest.model.startManualOffer(stunURL: nil)
        }
        XCTAssertEqual(guest.phase, .viewerOffer, guest.model.errorMessage ?? "")
    }

    func testToolReturnRequiresFirstGrantOnAutomaticReconnectAndMatchingPresentation() async throws {
        let suite = "JIKA.terminal.return." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        }
        let phone = try identity()
        try phone.pair(with: identity().pairingCode)
        let model = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: preferences, pushRouteStore: TestPushRoutes())
        model.useSTUN = false
        let source = Date(timeIntervalSince1970: 42)
        let deliver = try XCTUnwrap(model.transport.onEvent)
        func reconnect(automatically: Bool) async {
            if model.phase != .idle { await model.reset() }
            if automatically {
                model.pendingTerminalReturn = PeerToolReturnPermission(source: source)
                model.pendingScreenReturn = PeerToolReturnPermission(source: source)
            }
            await model.createOffer()
            deliver(.connected(route: "UDP"))
            deliver(.terminalReady)
            XCTAssertNil(model.authorizedTerminalReturn)
            XCTAssertNil(model.authorizedScreenReturn)
        }
        await reconnect(automatically: true)
        deliver(.terminal(.permission(false)))
        deliver(.terminal(.permission(true)))
        model.transport.onRegisteredScreenGrant?(nil)
        model.transport.onRegisteredScreenGrant?(UUID())
        XCTAssertNil(model.authorizedTerminalReturn, "A grant after an explicit denial should require opening the terminal manually")
        XCTAssertNil(model.authorizedScreenReturn, "A subsequent grant must not reopen the screen after a denial")
        await reconnect(automatically: true)
        deliver(.terminal(.permission(true, allowsInput: false)))
        let permission = try XCTUnwrap(model.authorizedTerminalReturn)
        XCTAssertTrue(permission.mayReturn(to: source))
        XCTAssertFalse(permission.mayReturn(to: nil), "The user dismissed this terminal")
        XCTAssertFalse(permission.mayReturn(to: source.addingTimeInterval(1)), "A different terminal is showing")
        XCTAssertFalse(permission.mayReturn(to: source, at: .now + .seconds(13)))
        model.transport.onRegisteredScreenGrant?(UUID())
        let screenReturn = try XCTUnwrap(model.authorizedScreenReturn)
        XCTAssertTrue(screenReturn.mayReturn(to: source))
        XCTAssertFalse(screenReturn.mayReturn(to: nil))
        model.transport.onRegisteredScreenGrant?(nil)
        XCTAssertNil(model.authorizedScreenReturn)
        deliver(.terminal(.permission(false)))
        XCTAssertNil(model.authorizedTerminalReturn)
        await reconnect(automatically: false)
        deliver(.terminal(.permission(true)))
        model.transport.onRegisteredScreenGrant?(UUID())
        XCTAssertNil(model.authorizedTerminalReturn)
        XCTAssertNil(model.authorizedScreenReturn)
        await model.reset()
    }

    func testActivationWhileLockedEndsTheAssertionButDefersRestoration() async throws {
        let suite = "JIKA.lifecycle.lock." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        }
        let phone = try identity(), mac = try identity()
        try phone.pair(with: mac.pairingCode)
        let target = ViewerResumeTarget(fingerprint: mac.fingerprint, tool: .terminal, source: Date(),
                                        terminalTabID: UUID(), connectionID: UUID())
        defaults.set(try JSONEncoder().encode(target), forKey: "viewer.visibleRegisteredTool.v1")
        defaults.set(true, forKey: "phone.appLock.enabled")
        var unlock: PhoneAppLock.Reply?
        let lock = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in unlock = reply })
        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        let home = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: defaults)
        let notifications = NotificationCenter(), activities = Activities()
        let lifecycle = PhoneConnectionLifecycle(connections: home, notifications: notifications,
                                                  beginActivity: activities.begin, endActivity: { activities.ended.append($0) })
        lifecycle.appLock = lock
        let guests = OutgoingGuests()
        lifecycle.observeGuests(guests)
        let guest = try guests.open(.manual) { nil }
        try await prepareViewer(guest)
        defer { guest.model.stop() }
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        lock.scenePhaseChanged(.active)
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(activities.ended.map(\.rawValue), [1])
        XCTAssertTrue(lock.isShielded)
        XCTAssertNil(home.restoreVisibleTool(), "The app notification alone must not activate recovery")
        XCTAssertTrue(home.links.isEmpty)
        try XCTUnwrap(unlock)(.success(()))
        lifecycle.becameActive()
        XCTAssertEqual(home.restoreVisibleTool(), target)
        home.forgetVisibleTool()
        await home.disconnect(mac.fingerprint)
    }

    func testSharedAssertionEndsOnForegroundOrLastSessionEnding() async throws {
        let notifications = NotificationCenter()
        let activities = Activities()
        let lifecycle = PhoneConnectionLifecycle(connections: makeConnections(), notifications: notifications,
                                                beginActivity: activities.begin, endActivity: { activities.ended.append($0) })
        let firstScene = OutgoingGuests()
        let otherScene = OutgoingGuests()
        lifecycle.observeGuests(firstScene)
        lifecycle.observeGuests(otherScene)
        let first = try firstScene.open(.qr) { nil }
        let second = try otherScene.open(.manual) { nil }
        notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertTrue(activities.expirations.isEmpty, "An idle QR scanner is not a connection")
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await prepareViewer(first)
        try await prepareViewer(second)
        defer { first.model.stop(); second.model.stop() }
        notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(activities.expirations.count, 1)
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(activities.ended.map(\.rawValue), [1])
        notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertEqual(activities.expirations.count, 2)
        try XCTUnwrap(activities.expirations.first)()
        XCTAssertEqual(activities.ended.map(\.rawValue), [1], "An expired handler belongs to its original transition")
        first.model.stop()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(activities.ended.map(\.rawValue), [1])
        second.model.stop()
        let deadline = ContinuousClock.now + .seconds(2)
        while activities.ended.count == 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(activities.ended.map(\.rawValue), [1, 2])
    }

    func testLongInactivePeriodDoesNotUseUpBackgroundHandoff() async throws {
        let notifications = NotificationCenter()
        let activities = Activities()
        let lifecycle = PhoneConnectionLifecycle(connections: makeConnections(), notifications: notifications,
                                                inactiveHandoffDuration: .milliseconds(25),
                                                beginActivity: activities.begin, endActivity: { activities.ended.append($0) })
        let guests = OutgoingGuests()
        lifecycle.observeGuests(guests)
        let guest = try guests.open(.qr) { nil }
        try await prepareViewer(guest)
        defer { guest.model.stop() }
        notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        while activities.ended.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(activities.ended.map(\.rawValue), [1])
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(activities.expirations.count, 2)
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertEqual(activities.ended.map(\.rawValue), [1], "Keep the actual background handoff until UIKit expires it")
        try XCTUnwrap(activities.expirations.first)()
        XCTAssertEqual(activities.ended.map(\.rawValue), [1], "Ignore the first activity's stale expiration")
        try XCTUnwrap(activities.expirations.last)()
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(activities.ended.map(\.rawValue), [1, 2])
        XCTAssertEqual(activities.expirations.count, 2)
    }
}
#endif
