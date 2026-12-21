import Combine
import UIKit

/// Gives live peer connections a brief handoff window when the whole app leaves the foreground.
@MainActor
final class PhoneConnectionLifecycle {
    typealias Expiration = @MainActor @Sendable () -> Void
    typealias BeginActivity = @MainActor (@escaping Expiration) -> UIBackgroundTaskIdentifier

    private let connections: OutgoingConnections
    weak var appLock: PhoneAppLock?
    private let inactiveHandoffDuration: Duration
    private let beginActivity: BeginActivity
    private let endActivity: @MainActor (UIBackgroundTaskIdentifier) -> Void
    private let guestObservers = NSMapTable<OutgoingGuests, AnyCancellable>.weakToStrongObjects()
    private var observers = Set<AnyCancellable>()
    private var leavingForeground = false
    private var inBackground = false
    private var requestedThisTransition = false
    private var activityID = UIBackgroundTaskIdentifier.invalid
    private var generation = 0
    private var inactiveDeadline: Task<Void, Never>?
    private var releasedWhileInactive = false
    private var checkScheduled = false

    init(connections: OutgoingConnections, notifications: NotificationCenter = .default,
         inactiveHandoffDuration: Duration = .seconds(8),
         beginActivity: @escaping BeginActivity = { expiration in
             UIApplication.shared.beginBackgroundTask(withName: "JIKA peer connection handoff", expirationHandler: expiration)
         },
         endActivity: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }) {
        self.connections = connections
        self.inactiveHandoffDuration = inactiveHandoffDuration
        self.beginActivity = beginActivity
        self.endActivity = endActivity
        connections.objectWillChange.sink { [weak self] in self?.scheduleCheck() }.store(in: &observers)
        notifications.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in self?.prepareForBackground() }.store(in: &observers)
        notifications.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.enteredBackground() }.store(in: &observers)
        notifications.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.becameActive() }.store(in: &observers)
    }

    func observeGuests(_ guests: OutgoingGuests) {
        guard guestObservers.object(forKey: guests) == nil else { return }
        let observer = guests.objectWillChange.sink { [weak self] in self?.scheduleCheck() }
        guestObservers.setObject(observer, forKey: guests)
        scheduleCheck()
    }

    private var hasConnectionWork: Bool {
        if connections.links.contains(where: { link in
            switch link.model.phase {
            case .idle: return link.model.pushBusy || link.model.cloudBusy
            case .ended, .resetting: return false
            default: return true
            }
        }) { return true }
        for case let guests as OutgoingGuests in guestObservers.keyEnumerator() {
            if guests.sessions.contains(where: { $0.phase != .idle && $0.phase != .ended }) { return true }
        }
        return false
    }

    private func prepareForBackground() {
        guard !leavingForeground else { return }
        leavingForeground = true
        connections.clientWillResignActive()
        checkActivity()
    }

    private func enteredBackground() {
        guard !inBackground else { return }
        leavingForeground = true
        inBackground = true
        inactiveDeadline?.cancel()
        inactiveDeadline = nil
        if releasedWhileInactive { requestedThisTransition = false }
        connections.clientDidEnterBackground()
        checkActivity()
    }

    // Scene activation can precede the matching UIApplication notification on a background launch.
    func becameActive() {
        // Always return UIKit's assertion promptly. If Face ID is still covering
        // the scene, ContentView calls us again after successful authentication.
        defer {
            if appLock?.isShielded != true { connections.clientDidBecomeActive() }
        }
        guard leavingForeground else { return }
        leavingForeground = false
        requestedThisTransition = false
        releasedWhileInactive = false
        releaseActivity()
        inBackground = false
    }

    // Model publishers fire before the write. Coalesce notifications until their values are current.
    private func scheduleCheck() {
        guard leavingForeground, !checkScheduled, !requestedThisTransition || activityID != .invalid else { return }
        checkScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.checkScheduled = false
            self.checkActivity()
        }
    }

    private func checkActivity() {
        guard leavingForeground else { return }
        guard hasConnectionWork else {
            if activityID != .invalid {
                requestedThisTransition = false
                releaseActivity()
            }
            return
        }
        guard !requestedThisTransition else { return }
        requestedThisTransition = true
        generation += 1
        let attempt = generation
        activityID = beginActivity { [weak self] in
            guard let self, self.generation == attempt else { return }
            GuestDiagnostics.record("viewer.background-task.expired")
            self.releaseActivity()
        }
        guard activityID != .invalid else { return }
        GuestDiagnostics.record("viewer.background-task.begin")
        // Control Center can leave the app inactive for minutes without actually backgrounding.
        // When backgrounded, UIKit's expiration handler owns the remaining execution time.
        guard !inBackground else { return }
        inactiveDeadline = Task { [weak self, inactiveHandoffDuration] in
            do { try await Task.sleep(for: inactiveHandoffDuration) } catch { return }
            guard let self, !self.inBackground, self.generation == attempt else { return }
            self.releasedWhileInactive = true
            self.releaseActivity()
        }
    }

    private func releaseActivity() {
        guard activityID != .invalid else { return }
        inactiveDeadline?.cancel()
        inactiveDeadline = nil
        let id = activityID
        activityID = .invalid
        endActivity(id)
        GuestDiagnostics.record("viewer.background-task.end")
    }
}
