import Foundation
import IOKit.pwr_mgt

/// One display assertion for this Mac, even when several peers are viewing it.
@MainActor
final class MacDisplayAwakeController {
    static let shared = MacDisplayAwakeController()

    private let preferences: UserDefaults
    private let acquire: () -> IOPMAssertionID?
    private let release: (IOPMAssertionID) -> Void
    private var preferenceObserver: NSObjectProtocol?
    private var shares: Set<UUID> = []
    private var assertion: IOPMAssertionID?

    init(preferences: UserDefaults = .standard,
         acquire: @escaping () -> IOPMAssertionID? = MacDisplayAwakeController.preventIdleDisplaySleep,
         release: @escaping (IOPMAssertionID) -> Void = { IOPMAssertionRelease($0) }) {
        self.preferences = preferences
        self.acquire = acquire
        self.release = release
    }

    func start() {
        guard preferenceObserver == nil else { return }
        MacScreenSharingPreferences.migrateDisplayAwakePreference(in: preferences)
        preferenceObserver = NotificationCenter.default.addObserver(
            forName: MacScreenSharingPreferences.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAssertion() }
        }
        updateAssertion()
    }

    func setSharing(_ id: UUID, active: Bool) {
        if active { shares.insert(id) } else { shares.remove(id) }
        updateAssertion()
    }

    func stop() {
        if let preferenceObserver { NotificationCenter.default.removeObserver(preferenceObserver) }
        preferenceObserver = nil
        shares.removeAll()
        updateAssertion()
    }

    private func updateAssertion() {
        let mode = MacScreenSharingPreferences.displayAwakeMode(in: preferences)
        let keepAwake = preferenceObserver != nil && preferences.bool(forKey: MacScreenSharingPreferences.displayAwakeEnabledKey)
            && (mode == .whileRunning || !shares.isEmpty)
        if keepAwake {
            if assertion == nil { assertion = acquire() }
        } else if let assertion {
            release(assertion)
            self.assertion = nil
        }
    }

    private nonisolated static func preventIdleDisplaySleep() -> IOPMAssertionID? {
        var id = IOPMAssertionID()
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "JIKA: Keep the display awake" as CFString, &id)
        guard result == kIOReturnSuccess else {
            GuestDiagnostics.record("host.display.keep-awake-failed code=\(result)")
            return nil
        }
        return id
    }

    deinit {
        if let preferenceObserver { NotificationCenter.default.removeObserver(preferenceObserver) }
        if let assertion { release(assertion) }
    }
}
