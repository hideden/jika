import LocalAuthentication
import SwiftUI

@MainActor
final class PhoneAppLock: ObservableObject {
    typealias Reply = @MainActor (Result<Void, Error>) -> Void
    typealias Evaluate = @MainActor (LAContext, String, @escaping Reply) -> Void

    private static let enabledKey = "phone.appLock.enabled"
    private static let minutesKey = "phone.appLock.reauthenticationMinutes"
    private let defaults: UserDefaults
    private let now: () -> ContinuousClock.Instant
    private let evaluate: Evaluate

    @Published private(set) var isEnabled: Bool
    @Published private(set) var isLocked: Bool
    @Published private(set) var errorMessage: String?
    @Published private var minutes: Int
    @Published private var phase = ScenePhase.inactive
    @Published private var context: LAContext?
    private var backgroundedAt: ContinuousClock.Instant?
    private var promptOnActivation: Bool

    init(defaults: UserDefaults = .standard, now: @escaping () -> ContinuousClock.Instant = { .now },
         evaluate: @escaping Evaluate = PhoneAppLock.evaluateBiometrics) {
        self.defaults = defaults
        self.now = now
        self.evaluate = evaluate
        let enabled = defaults.bool(forKey: Self.enabledKey)
        isEnabled = enabled
        isLocked = enabled
        promptOnActivation = enabled
        let savedMinutes = defaults.integer(forKey: Self.minutesKey)
        minutes = (0...30).contains(savedMinutes) ? savedMinutes : 0
    }

    var isAuthenticating: Bool { context != nil }
    var isShielded: Bool { isEnabled && (isLocked || phase != .active) }

    var reauthenticationMinutes: Int {
        get { minutes }
        set {
            guard (0...30).contains(newValue), newValue != minutes else { return }
            minutes = newValue
            defaults.set(newValue, forKey: Self.minutesKey)
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled, phase == .active, !isLocked, !isAuthenticating else { return }
        if enabled {
            authenticate(enabling: true)
        } else {
            defaults.set(false, forKey: Self.enabledKey)
            isEnabled = false
            errorMessage = nil
        }
    }

    func scenePhaseChanged(_ newPhase: ScenePhase) {
        guard newPhase != phase else { return }
        switch newPhase {
        case .background:
            if isEnabled, backgroundedAt == nil { backgroundedAt = now() }
            if isEnabled, minutes == 0 { isLocked = true }
            promptOnActivation = isLocked
            // Discard even a successful reply if its prompt belonged to a prior visit.
            let previousContext = context
            context = nil
            previousContext?.invalidate()
        case .active:
            if let start = backgroundedAt, start.duration(to: now()) >= .seconds(minutes * 60) {
                isLocked = true
                promptOnActivation = true
            }
            backgroundedAt = nil
        default:
            // The biometric prompt itself may make the scene inactive.
            break
        }
        phase = newPhase
        if newPhase == .active, promptOnActivation {
            promptOnActivation = false
            retryUnlock()
        }
    }

    func retryUnlock() {
        guard isLocked, phase == .active, !isAuthenticating else { return }
        authenticate(enabling: false)
    }

    private func authenticate(enabling: Bool) {
        errorMessage = nil
        let attempt = LAContext()
        context = attempt
        let reason = enabling ? L(.appLockEnableReason) : L(.appLockUnlockReason)
        evaluate(attempt, reason) { [weak self, weak attempt] result in
            guard let self, let attempt, attempt === self.context else { return }
            self.context = nil
            switch result {
            case .success:
                if enabling {
                    self.defaults.set(true, forKey: Self.enabledKey)
                    self.isEnabled = true
                }
                self.isLocked = false
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private static func evaluateBiometrics(context: LAContext, reason: String, reply: @escaping Reply) {
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        context.localizedFallbackTitle = ""
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
            reply(.failure(error ?? LAError(.biometryNotAvailable)))
            return
        }
        context.evaluatePolicy(policy, localizedReason: reason) { success, error in
            Task { @MainActor in
                reply(success ? .success(()) : .failure(error ?? LAError(.authenticationFailed)))
            }
        }
    }
}
