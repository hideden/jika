#if os(iOS)
import LocalAuthentication
import XCTest
@testable import JIKA

@MainActor
final class PhoneAppLockTests: XCTestCase {
    private final class Prompts {
        var replies: [PhoneAppLock.Reply] = []
        var reasons: [String] = []
        private var contexts: [LAContext] = []

        func evaluate(_ context: LAContext, _ reason: String, _ reply: @escaping PhoneAppLock.Reply) {
            contexts.append(context)
            reasons.append(reason)
            replies.append(reply)
        }
    }

    /// Stands in for the Keychain item, which outlives the preferences of a deleted app.
    private final class Marker {
        var enabled = false
        var writes: [Bool] = []

        var value: PhoneAppLockMarker {
            PhoneAppLockMarker(load: { self.enabled }, store: { enabled in
                self.enabled = enabled
                self.writes.append(enabled)
            })
        }
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "JIKA.PhoneAppLock.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testEnablingRequiresSuccessAndEachColdLaunchStartsLocked() throws {
        let defaults = try makeDefaults()
        let prompts = Prompts()
        let lock = PhoneAppLock(defaults: defaults, evaluate: prompts.evaluate)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(lock.isShielded)
        XCTAssertTrue(prompts.replies.isEmpty)
        lock.setEnabled(true)
        try XCTUnwrap(prompts.replies.last)(.failure(LAError(.biometryNotAvailable)))
        XCTAssertNotNil(lock.errorMessage)
        XCTAssertFalse(PhoneAppLock(defaults: defaults).isEnabled)

        lock.setEnabled(true)
        XCTAssertNil(lock.errorMessage)
        lock.scenePhaseChanged(.inactive)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertTrue(lock.isEnabled)
        XCTAssertTrue(lock.isShielded)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.isShielded)
        lock.reauthenticationMinutes = 30

        let relaunched = PhoneAppLock(defaults: defaults, evaluate: prompts.evaluate)
        XCTAssertTrue(relaunched.isLocked)
        XCTAssertEqual(relaunched.reauthenticationMinutes, 30)
        relaunched.scenePhaseChanged(.active)
        relaunched.scenePhaseChanged(.inactive)
        try XCTUnwrap(prompts.replies.last)(.failure(LAError(.userCancel)))
        relaunched.scenePhaseChanged(.active)
        XCTAssertEqual(prompts.replies.count, 3)
        XCTAssertTrue(relaunched.isLocked)
        relaunched.setEnabled(false)
        XCTAssertTrue(relaunched.isEnabled)
        relaunched.retryUnlock()
        relaunched.retryUnlock()
        XCTAssertEqual(prompts.replies.count, 4)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertFalse(relaunched.isShielded)
        relaunched.setEnabled(false)
        XCTAssertEqual(prompts.replies.count, 5, "Turning the lock off must ask who is asking.")
        XCTAssertEqual(prompts.reasons, [L(.appLockEnableReason), L(.appLockEnableReason), L(.appLockUnlockReason),
                                         L(.appLockUnlockReason), L(.appLockDisableReason)])
        XCTAssertTrue(relaunched.isEnabled)
        XCTAssertTrue(PhoneAppLock(defaults: defaults).isEnabled)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertFalse(relaunched.isEnabled)
        XCTAssertFalse(relaunched.isShielded)
        XCTAssertNil(relaunched.errorMessage)
        XCTAssertFalse(PhoneAppLock(defaults: defaults).isEnabled)
    }

    func testTurningOffKeepsTheLockOnWhenAuthenticationFailsOrItsPromptIsAbandoned() throws {
        let defaults = try makeDefaults()
        let prompts = Prompts()
        let lock = PhoneAppLock(defaults: defaults, evaluate: prompts.evaluate)
        lock.scenePhaseChanged(.active)
        lock.setEnabled(true)
        try XCTUnwrap(prompts.replies.last)(.success(()))

        lock.setEnabled(false)
        lock.setEnabled(false)
        XCTAssertEqual(prompts.replies.count, 2)
        lock.scenePhaseChanged(.inactive)
        try XCTUnwrap(prompts.replies.last)(.failure(LAError(.userCancel)))
        lock.scenePhaseChanged(.active)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertFalse(lock.isShielded)
        XCTAssertNotNil(lock.errorMessage)
        XCTAssertTrue(PhoneAppLock(defaults: defaults).isEnabled)

        lock.reauthenticationMinutes = 1
        lock.setEnabled(false)
        XCTAssertNil(lock.errorMessage)
        let withinDelay = try XCTUnwrap(prompts.replies.last)
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        withinDelay(.success(()))
        XCTAssertEqual(prompts.replies.count, 3)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertFalse(lock.isShielded)
        XCTAssertFalse(lock.isAuthenticating)

        lock.reauthenticationMinutes = 0
        lock.setEnabled(false)
        try XCTUnwrap(prompts.replies.last)(.failure(LAError(.userCancel)))
        XCTAssertNotNil(lock.errorMessage)
        lock.scenePhaseChanged(.background)
        XCTAssertTrue(lock.isLocked)
        XCTAssertNil(lock.errorMessage, "The lock screen must not open with a failure from Settings.")
        lock.scenePhaseChanged(.active)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertFalse(lock.isShielded)

        lock.setEnabled(false)
        let beforeLocking = try XCTUnwrap(prompts.replies.last)
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        beforeLocking(.success(()))
        XCTAssertEqual(prompts.replies.count, 7)
        XCTAssertEqual(prompts.reasons.last, L(.appLockUnlockReason))
        XCTAssertTrue(lock.isEnabled)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isAuthenticating)
        XCTAssertTrue(PhoneAppLock(defaults: defaults).isEnabled)
    }

    func testReinstallKeepsTheLockUntilItIsTurnedOffWithAuthentication() throws {
        let marker = Marker()
        let prompts = Prompts()
        let lock = PhoneAppLock(defaults: try makeDefaults(), marker: marker.value, evaluate: prompts.evaluate)
        lock.scenePhaseChanged(.active)
        lock.setEnabled(true)
        XCTAssertFalse(marker.enabled)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertTrue(marker.enabled)
        lock.reauthenticationMinutes = 30

        // Deleting the app erases its preferences but not its Keychain items.
        let erased = try makeDefaults()
        let reinstalled = PhoneAppLock(defaults: erased, marker: marker.value, evaluate: prompts.evaluate)
        XCTAssertTrue(reinstalled.isEnabled)
        XCTAssertTrue(reinstalled.isLocked)
        XCTAssertEqual(reinstalled.reauthenticationMinutes, 0)
        XCTAssertTrue(PhoneAppLock(defaults: erased).isEnabled, "The restored setting should be saved again.")
        reinstalled.scenePhaseChanged(.active)
        XCTAssertEqual(prompts.replies.count, 2)
        reinstalled.setEnabled(false)
        XCTAssertTrue(marker.enabled)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertFalse(reinstalled.isShielded)

        reinstalled.setEnabled(false)
        XCTAssertTrue(marker.enabled, "The marker must stay until the owner is confirmed.")
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertFalse(marker.enabled)
        XCTAssertEqual(marker.writes, [true, false])
        let afterTurningOff = PhoneAppLock(defaults: try makeDefaults(), marker: marker.value)
        XCTAssertFalse(afterTurningOff.isEnabled)
        XCTAssertFalse(afterTurningOff.isLocked)
    }

    func testLockTurnedOnBeforeTheMarkerExistedIsMarkedAtLaunch() throws {
        let marker = Marker()
        XCTAssertFalse(PhoneAppLock(defaults: try makeDefaults(), marker: marker.value).isEnabled)
        XCTAssertTrue(marker.writes.isEmpty, "A lock that was never on must not create the marker.")

        // Suite defaults get no Keychain marker, like the release that kept the setting only in the preferences.
        let defaults = try makeDefaults()
        let earlier = PhoneAppLock(defaults: defaults, evaluate: { _, _, reply in reply(.success(())) })
        earlier.scenePhaseChanged(.active)
        earlier.setEnabled(true)
        XCTAssertTrue(earlier.isEnabled)

        let updated = PhoneAppLock(defaults: defaults, marker: marker.value)
        XCTAssertTrue(updated.isLocked)
        XCTAssertEqual(marker.writes, [true])
        XCTAssertTrue(PhoneAppLock(defaults: try makeDefaults(), marker: marker.value).isLocked)
    }

    func testLaunchBeforeTheFirstUnlockLocksOnceTheSettingCanBeRead() throws {
        // Before the device's first unlock neither the preferences nor the Keychain item can be read.
        let marker = Marker()
        marker.enabled = true
        var readable = false
        let stored = PhoneAppLockMarker(load: { readable && marker.enabled }, store: { marker.value.store($0) })
        let prompts = Prompts()
        let lock = PhoneAppLock(defaults: try makeDefaults(), marker: stored, evaluate: prompts.evaluate)
        XCTAssertFalse(lock.isEnabled)

        readable = true
        lock.scenePhaseChanged(.active)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertTrue(lock.isShielded)
        XCTAssertEqual(prompts.replies.count, 1, "Coming to the front asks for Face ID at once.")
        prompts.replies[0](.success(()))
        XCTAssertFalse(lock.isLocked)

        // Turned off with authentication, the setting is not read back as on.
        lock.setEnabled(false)
        prompts.replies[1](.success(()))
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.isEnabled)
    }

    func testPasscodeStandsInOnlyWhenBiometricsCannotBeUsedAtAll() {
        for passcodeAvailable in [true, false] {
            XCTAssertEqual(PhoneAppLock.policy(biometricsError: nil, passcodeAvailable: passcodeAvailable),
                           .deviceOwnerAuthenticationWithBiometrics)
        }
        for unusable in [LAError.Code.biometryNotAvailable, .biometryNotEnrolled, .biometryLockout] {
            XCTAssertEqual(PhoneAppLock.policy(biometricsError: unusable, passcodeAvailable: true),
                           .deviceOwnerAuthentication, "\(unusable.rawValue)")
            // With no device passcode either, there is nothing to ask for.
            XCTAssertNil(PhoneAppLock.policy(biometricsError: unusable, passcodeAvailable: false), "\(unusable.rawValue)")
        }
        // A cancelled or failed attempt must not turn into a passcode prompt.
        for other in [LAError.Code.userCancel, .authenticationFailed, .systemCancel, .appCancel, .userFallback,
                      .passcodeNotSet, .invalidContext, .notInteractive] {
            XCTAssertNil(PhoneAppLock.policy(biometricsError: other, passcodeAvailable: true), "\(other.rawValue)")
        }
    }

    func testRecentReturnsPreserveAccessAndTheExactDeadlineRequiresBiometrics() throws {
        let defaults = try makeDefaults()
        let prompts = Prompts()
        var time = ContinuousClock.now
        let lock = PhoneAppLock(defaults: defaults, now: { time }, evaluate: prompts.evaluate)
        lock.scenePhaseChanged(.active)
        lock.setEnabled(true)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        lock.reauthenticationMinutes = 1
        lock.scenePhaseChanged(.inactive)
        XCTAssertTrue(lock.isShielded)
        lock.scenePhaseChanged(.background)
        time += .seconds(59)
        lock.scenePhaseChanged(.inactive)
        XCTAssertTrue(lock.isShielded)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.isShielded)
        XCTAssertEqual(prompts.replies.count, 1)

        lock.scenePhaseChanged(.background)
        time += .seconds(60)
        lock.scenePhaseChanged(.active)
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(prompts.replies.count, 2)
        try XCTUnwrap(prompts.replies.last)(.success(()))

        lock.reauthenticationMinutes = 0
        lock.scenePhaseChanged(.inactive)
        lock.scenePhaseChanged(.active)
        XCTAssertFalse(lock.isLocked)
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(prompts.replies.count, 3)
    }

    func testBackgroundInvalidatesPendingEnableAndUnlockReplies() throws {
        let prompts = Prompts()
        let lock = PhoneAppLock(defaults: try makeDefaults(), evaluate: prompts.evaluate)
        lock.scenePhaseChanged(.active)
        lock.setEnabled(true)
        let staleEnable = try XCTUnwrap(prompts.replies.last)
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        staleEnable(.success(()))
        XCTAssertFalse(lock.isEnabled)
        XCTAssertFalse(lock.isAuthenticating)
        lock.setEnabled(true)
        try XCTUnwrap(prompts.replies.last)(.success(()))

        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        let staleUnlock = try XCTUnwrap(prompts.replies.last)
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        staleUnlock(.success(()))
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.isAuthenticating)
        try XCTUnwrap(prompts.replies.last)(.success(()))
        XCTAssertFalse(lock.isShielded)
    }
}
#endif
