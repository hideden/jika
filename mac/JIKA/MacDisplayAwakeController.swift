import Foundation
import Combine
import IOKit.pwr_mgt

/// One display assertion for this Mac, even when several peers are viewing it.
@MainActor
final class MacDisplayAwakeController: ObservableObject {
    static let shared = MacDisplayAwakeController()
    static let hasLid = MacClosedLidSession.hasLid

    private let preferences: UserDefaults
    private let supportsLid: Bool
    typealias MakeLidLease = @MainActor (@escaping @MainActor (MacLidPowerStatus) -> Void) -> MacClosedLidLease
    private let makeLidLease: MakeLidLease?
    private let acquire: () -> IOPMAssertionID?
    private let release: (IOPMAssertionID) -> Void
    private var preferenceObserver: NSObjectProtocol?
    private var shares: Set<UUID> = []
    private var assertion: IOPMAssertionID?
    private var lidLease: MacClosedLidLease?
    private var lidRequestID: UUID?
    @Published private(set) var lidStatus: MacLidPowerStatus = .idle

    init(preferences: UserDefaults = .standard,
         acquire: @escaping () -> IOPMAssertionID? = MacDisplayAwakeController.preventIdleDisplaySleep,
         release: @escaping (IOPMAssertionID) -> Void = { IOPMAssertionRelease($0) },
         hasLid: Bool = MacClosedLidSession.hasLid,
         makeLidLease: MakeLidLease? = nil) {
        self.preferences = preferences
        self.acquire = acquire
        self.release = release
        supportsLid = hasLid
        if let makeLidLease { self.makeLidLease = makeLidLease }
        else if preferences === UserDefaults.standard && ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] != "1" {
            self.makeLidLease = { MacLidPowerClient(report: $0) }
        } else { self.makeLidLease = nil }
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

    func retryLidPower() {
        lidLease?.retryRequest()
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

        let enableLidService = preferenceObserver != nil && supportsLid &&
            preferences.bool(forKey: MacScreenSharingPreferences.displayAwakeEnabledKey) &&
            preferences.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey)
        if enableLidService, let makeLidLease {
            if lidLease == nil {
                let id = UUID()
                lidRequestID = id
                lidLease = makeLidLease { [weak self] status in
                    guard let self, self.lidRequestID == id else { return }
                    self.lidStatus = status
                }
            }
            // Prepare administrator approval even before the first sharing session starts.
            lidLease?.setHeld(keepAwake)
        } else if let lease = lidLease {
            lidRequestID = nil
            lidLease = nil
            lidStatus = .idle
            lease.stop()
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
        if let lidLease { Task { @MainActor in lidLease.stop() } }
    }
}
