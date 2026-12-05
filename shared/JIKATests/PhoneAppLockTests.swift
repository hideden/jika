#if os(iOS)
import LocalAuthentication
import XCTest
@testable import JIKA

@MainActor
final class PhoneAppLockTests: XCTestCase {
    private final class Prompts {
        var replies: [PhoneAppLock.Reply] = []
        private var contexts: [LAContext] = []

        func evaluate(_ context: LAContext, _ reason: String, _ reply: @escaping PhoneAppLock.Reply) {
            contexts.append(context)
            replies.append(reply)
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
        XCTAssertFalse(PhoneAppLock(defaults: defaults).isEnabled)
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
