#if os(iOS)
import CryptoKit
import LocalAuthentication
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class PhoneAppLockPresentationTests: XCTestCase {
    func testLockedLaunchWaitsForBiometricsAndOpensHomeWithAPreviouslyVisibleScreen() async throws {
        let suite = "JIKA.phone.lock.presentation." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ConnectionRoute.icloud.setEnabled(false, in: defaults)
        let enrollment = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in reply(.success(())) })
        enrollment.scenePhaseChanged(.active)
        enrollment.setEnabled(true)
        var finishAuthentication: PhoneAppLock.Reply?
        let lock = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in finishAuthentication = reply })
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        }
        let phone = try identity()
        let mac = try identity()
        try phone.pair(with: mac.pairingCode)
        let target = ViewerResumeTarget(fingerprint: mac.fingerprint, tool: .screen, source: Date(),
                                        terminalTabID: nil, connectionID: UUID())
        defaults.set(try JSONEncoder().encode(target), forKey: "viewer.visibleRegisteredTool.v1")
        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        let connections = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: defaults)
        let root = ContentView(connections: connections, lifecycle: PhoneConnectionLifecycle(connections: connections),
                               appLock: lock)
            .defaultAppStorage(defaults)
            .environment(\.scenePhase, .active)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        lock.scenePhaseChanged(.active)
        window.layoutIfNeeded()
        let unlock = try XCTUnwrap(finishAuthentication)
        let shield = try XCTUnwrap(visibleShield(above: window), "A lock window must cover the app before authentication completes.")
        XCTAssertNil(navigationBar(in: window), "The device list must not be mounted behind the lock screen.")
        XCTAssertNil(connections.link(for: mac.fingerprint))

        unlock(.success(()))
        let deadline = ContinuousClock.now + .seconds(3)
        while navigationBar(in: window)?.items?.isEmpty != false, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            window.layoutIfNeeded()
        }
        let bar = try XCTUnwrap(navigationBar(in: window))
        XCTAssertTrue(shield.isHidden)
        XCTAssertEqual(bar.items?.count, 1, "The home screen should be the only navigation destination after unlocking.")
        XCTAssertNil(connections.link(for: mac.fingerprint), "Unlocking must not reconnect the previously visible screen.")
        XCTAssertNil(defaults.data(forKey: "viewer.visibleRegisteredTool.v1"))
    }

    func testFullScreenModalReturnsWithinGracePeriodAndClosesWhenLocked() async throws {
        let suite = "JIKA.phone.lock.modal." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = ContinuousClock.now
        var prompts = 0
        var unlock: PhoneAppLock.Reply?
        let lock = PhoneAppLock(defaults: defaults, now: { now }, evaluate: { _, _, reply in
            prompts += 1
            if prompts == 1 { reply(.success(())) } else { unlock = reply }
        })
        lock.scenePhaseChanged(.active)
        lock.setEnabled(true)
        lock.reauthenticationMinutes = 1

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let presenter = UIHostingController(rootView: Color.clear.background { PhoneAppLockOverlay(appLock: lock) })
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let modal = UIViewController()
        modal.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { continuation in
            presenter.present(modal, animated: false) { continuation.resume() }
        }
        let modalWindow = try XCTUnwrap(modal.view.window)
        XCTAssertNil(visibleShield(above: modalWindow))

        lock.scenePhaseChanged(.background)
        let coverDeadline = ContinuousClock.now + .seconds(3)
        while visibleShield(above: modalWindow) == nil, ContinuousClock.now < coverDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let shield = try XCTUnwrap(visibleShield(above: modalWindow))
        XCTAssertTrue(shield.convert(shield.bounds, to: modalWindow).contains(modalWindow.bounds))
        XCTAssertEqual(shield.backgroundColor?.cgColor.alpha, 1)
        now += .seconds(59)
        lock.scenePhaseChanged(.active)
        let returnDeadline = ContinuousClock.now + .seconds(3)
        while !shield.isHidden, ContinuousClock.now < returnDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(visibleShield(above: modalWindow))
        XCTAssertTrue(presenter.presentedViewController === modal)
        XCTAssertTrue(modal.view.window === modalWindow)
        XCTAssertEqual(prompts, 1, "Returning within one minute should require only the original enrollment.")

        lock.scenePhaseChanged(.background)
        now += .seconds(60)
        lock.scenePhaseChanged(.active)
        let lockDeadline = ContinuousClock.now + .seconds(3)
        while presenter.presentedViewController != nil, ContinuousClock.now < lockDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(presenter.presentedViewController)
        XCTAssertFalse(shield.isHidden)
        try XCTUnwrap(unlock)(.success(()))
    }

    func testFailedRetryExplainsHowToRestoreBiometricsAndOffersSettings() async throws {
        let suite = "JIKA.phone.lock.recovery." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let enrollment = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in reply(.success(())) })
        enrollment.scenePhaseChanged(.active)
        enrollment.setEnabled(true)
        let reason = "Biometry is not available"
        let lock = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in
            reply(.failure(NSError(domain: LAError.errorDomain, code: LAError.Code.biometryNotAvailable.rawValue,
                                   userInfo: [NSLocalizedDescriptionKey: reason])))
        })
        lock.scenePhaseChanged(.active)
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(lock.errorMessage, reason)

        func letters(_ rows: [String]) -> String { rows.joined().lowercased().filter(\.isLetter) }
        // The first automatic attempt has failed: the screen already says what it is, how to unlock and why it failed.
        let launch = try await renderedRows(PhoneAppLockScreen(appLock: lock), height: 480,
                                            named: "Lock screen before a retry")
        XCTAssertTrue(letters(launch).contains("jikaislocked"), launch.description)
        XCTAssertTrue(letters(launch).contains("unlock"), launch.description)
        XCTAssertTrue(letters(launch).contains(letters([reason])), launch.description)
        XCTAssertFalse(letters(launch).contains("applockmessage"),
                       "The explanation must come from the string catalog: \(launch)")
        XCTAssertFalse(letters(launch).contains("opensettings"), launch.description)
        let retried = try await renderedRows(PhoneAppLockScreen(appLock: lock, didRetry: true), height: 620,
                                             named: "Lock screen after a failed retry")
        XCTAssertTrue(letters(retried).contains(letters([reason])), retried.description)
        XCTAssertTrue(letters(retried).contains("opensettings"), retried.description)
        XCTAssertFalse(letters(retried).contains("applockunavailablehint"),
                       "The hint must come from the string catalog: \(retried)")
    }

    func testLockScreenScrollsFromItsTitleAtTheLargestTextSize() async throws {
        let suite = "JIKA.phone.lock.textsize." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let enrollment = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in reply(.success(())) })
        enrollment.scenePhaseChanged(.active)
        enrollment.setEnabled(true)
        let lock = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in
            reply(.failure(LAError(.userCancel)))
        })
        lock.scenePhaseChanged(.active)

        // Centered without scrolling, content this tall would push its title above the screen.
        XCTAssertFalse(lock.needsDeviceSettings, "A cancelled prompt is retried, not fixed in Settings.")
        let screen = PhoneAppLockScreen(appLock: lock, didRetry: true).dynamicTypeSize(.accessibility5)
        let rows = try await renderedRows(screen, height: 480, named: "Lock screen at the largest text size")
        XCTAssertTrue(rows.joined().lowercased().filter(\.isLetter).contains("jikaislocked"), rows.description)
    }

    private func visibleShield(above window: UIWindow) -> UIWindow? {
        window.windowScene?.windows.first { candidate in
            !candidate.isHidden && candidate.windowLevel.rawValue > window.windowLevel.rawValue &&
                candidate.rootViewController?.view.accessibilityViewIsModal == true
        }
    }

    private func navigationBar(in view: UIView) -> UINavigationBar? {
        if let bar = view as? UINavigationBar { return bar }
        return view.subviews.lazy.compactMap { self.navigationBar(in: $0) }.first
    }
}
#endif
