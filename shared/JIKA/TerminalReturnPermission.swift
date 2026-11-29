import Foundation

/// A fresh permission on an automatically reauthenticated connection can reopen the tool the user was viewing.
struct PeerToolReturnPermission: Equatable {
    let source: Date
    private var deadline: ContinuousClock.Instant?

    init(source: Date) { self.source = source }

    mutating func didConnect(at now: ContinuousClock.Instant = .now) {
        if deadline == nil { deadline = now + .seconds(12) }
    }

    var isCurrent: Bool { mayReturn(to: source) }

    func mayReturn(to visibleConnection: Date?, at now: ContinuousClock.Instant = .now) -> Bool {
        guard source == visibleConnection, let deadline else { return false }
        return now <= deadline
    }
}
