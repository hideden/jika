import LocalAuthentication
import Security
import SwiftUI

/// Remembers that the lock is on where deleting the app cannot erase it.
/// The identity keys and registered Macs survive a reinstall in the Keychain, so the lock has to as well.
struct PhoneAppLockMarker {
    var load: () -> Bool
    var store: (Bool) -> Void

    // Not called `none`: the lock takes an optional marker, where `.none` would silently mean "use the default".
    static let absent = PhoneAppLockMarker(load: { false }, store: { _ in })

    static let keychain: PhoneAppLockMarker = {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "dev.hideden.jika") + ".appLock.v1",
            kSecAttrAccount as String: "enabled",
            kSecUseDataProtectionKeychain as String: true, kSecAttrSynchronizable as String: false]
        return PhoneAppLockMarker(load: {
            // An unreadable Keychain counts as off, like unreadable preferences: guessing "on" could lock the owner out.
            SecItemCopyMatching(item as CFDictionary, nil) == errSecSuccess
        }, store: { enabled in
            guard enabled else {
                _ = SecItemDelete(item as CFDictionary)
                return
            }
            let attributes: [String: Any] = [kSecValueData as String: Data([1]),
                                             kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            _ = SecItemAdd(item.merging(attributes) { _, value in value } as CFDictionary, nil)
        })
    }()
}

@MainActor
final class PhoneAppLock: ObservableObject {
    typealias Reply = @MainActor (Result<Void, Error>) -> Void
    typealias Evaluate = @MainActor (LAContext, String, @escaping Reply) -> Void

    private enum Purpose { case enable, disable, unlock }

    private static let enabledKey = "phone.appLock.enabled"
    private static let minutesKey = "phone.appLock.reauthenticationMinutes"
    private let defaults: UserDefaults
    private let marker: PhoneAppLockMarker
    private let now: () -> ContinuousClock.Instant
    private let evaluate: Evaluate

    @Published private(set) var isEnabled: Bool
    @Published private(set) var isLocked: Bool
    @Published private(set) var errorMessage: String?
    /// The last attempt failed because this device cannot confirm its owner at all (no passcode, biometrics
    /// switched off or locked out), which only Settings can change. A cancelled or failed match can just be retried.
    @Published private(set) var needsDeviceSettings = false
    @Published private var minutes: Int
    @Published private var phase = ScenePhase.inactive
    @Published private var context: LAContext?
    private var backgroundedAt: ContinuousClock.Instant?
    private var promptOnActivation: Bool

    init(defaults: UserDefaults = .standard, marker: PhoneAppLockMarker? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         evaluate: @escaping Evaluate = PhoneAppLock.evaluateDeviceOwner) {
        // Test suites must not read or write the app's real Keychain.
        let marker = marker
            ?? (defaults === UserDefaults.standard ? PhoneAppLockMarker.keychain : PhoneAppLockMarker.absent)
        self.defaults = defaults
        self.marker = marker
        self.now = now
        self.evaluate = evaluate
        let enabled = Self.storedSetting(defaults: defaults, marker: marker)
        isEnabled = enabled
        isLocked = enabled
        promptOnActivation = enabled
        let savedMinutes = defaults.integer(forKey: Self.minutesKey)
        minutes = (0...30).contains(savedMinutes) ? savedMinutes : 0
    }

    private static func storedSetting(defaults: UserDefaults, marker: PhoneAppLockMarker) -> Bool {
        let saved = defaults.bool(forKey: enabledKey)
        let marked = marker.load()
        if marked, !saved {
            // A reinstall erased the preferences. The delay starts again at "immediately".
            defaults.set(true, forKey: enabledKey)
        } else if saved, !marked {
            // Version 0.8.0 kept the setting only in the preferences.
            marker.store(true)
        }
        return saved || marked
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

    /// Both directions take effect only after the owner is confirmed.
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled, phase == .active, !isLocked, !isAuthenticating else { return }
        authenticate(enabled ? .enable : .disable)
    }

    func scenePhaseChanged(_ newPhase: ScenePhase) {
        guard newPhase != phase else { return }
        switch newPhase {
        case .background:
            if isEnabled, backgroundedAt == nil { backgroundedAt = now() }
            if isEnabled, minutes == 0, !isLocked {
                isLocked = true
                // A failed attempt to turn the lock off belongs to Settings, not to the lock screen.
                errorMessage = nil
            }
            promptOnActivation = isLocked
            // Discard even a successful reply if its prompt belonged to a prior visit.
            let previousContext = context
            context = nil
            previousContext?.invalidate()
        case .active:
            // A launch in the background before the device's first unlock cannot read either store, so it starts
            // unlocked. The owner has unlocked the device by the time the app is in front: read them again.
            if !isEnabled, Self.storedSetting(defaults: defaults, marker: marker) {
                isEnabled = true
                isLocked = true
                promptOnActivation = true
            }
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
        authenticate(.unlock)
    }

    private func authenticate(_ purpose: Purpose) {
        errorMessage = nil
        needsDeviceSettings = false
        let attempt = LAContext()
        context = attempt
        let reason = switch purpose {
        case .enable: L(.appLockEnableReason)
        case .disable: L(.appLockDisableReason)
        case .unlock: L(.appLockUnlockReason)
        }
        evaluate(attempt, reason) { [weak self, weak attempt] result in
            guard let self, let attempt, attempt === self.context else { return }
            self.context = nil
            switch result {
            case .success:
                switch purpose {
                case .enable:
                    self.defaults.set(true, forKey: Self.enabledKey)
                    self.marker.store(true)
                    self.isEnabled = true
                    self.isLocked = false
                case .disable:
                    self.defaults.set(false, forKey: Self.enabledKey)
                    self.marker.store(false)
                    self.isEnabled = false
                case .unlock:
                    self.isLocked = false
                }
            case .failure(let error):
                self.errorMessage = error.localizedDescription
                self.needsDeviceSettings = Self.requiresSettings(after: error)
            }
        }
    }

    static func requiresSettings(after error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == LAError.errorDomain, let code = LAError.Code(rawValue: error.code) else { return false }
        return [.passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout].contains(code)
    }

    /// Biometrics whenever they can be evaluated. The device passcode stands in only when biometrics cannot be
    /// used at all, never after a cancelled or failed attempt. `nil` means there is nothing to ask for.
    static func policy(biometricsError: LAError.Code?, passcodeAvailable: Bool) -> LAPolicy? {
        guard let biometricsError else { return .deviceOwnerAuthenticationWithBiometrics }
        switch biometricsError {
        case .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout:
            return passcodeAvailable ? .deviceOwnerAuthentication : nil
        default:
            return nil
        }
    }

    private static func evaluateDeviceOwner(context: LAContext, reason: String, reply: @escaping Reply) {
        let biometrics = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        var unavailable: NSError?
        var biometricsError: LAError.Code?
        if !context.canEvaluatePolicy(biometrics, error: &unavailable) {
            biometricsError = unavailable.flatMap { LAError.Code(rawValue: $0.code) } ?? .biometryNotAvailable
        }
        var noPasscode: NSError?
        let passcodeAvailable = biometricsError != nil
            && context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &noPasscode)
        guard let chosen = Self.policy(biometricsError: biometricsError, passcodeAvailable: passcodeAvailable) else {
            // A missing passcode is the reason the owner can act on.
            reply(.failure((noPasscode ?? unavailable) ?? LAError(.biometryNotAvailable)))
            return
        }
        // While biometrics work, the system prompt must not offer the passcode instead.
        if chosen == biometrics { context.localizedFallbackTitle = "" }
        context.evaluatePolicy(chosen, localizedReason: reason) { success, error in
            Task { @MainActor in
                reply(success ? .success(()) : .failure(error ?? LAError(.authenticationFailed)))
            }
        }
    }
}
