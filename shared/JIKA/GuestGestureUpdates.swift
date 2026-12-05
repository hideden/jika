import CoreGraphics
import Foundation

struct GuestGestureUpdates {
    private struct Drag {
        var lastSent: CGPoint
        var latest: CGPoint
    }

    private struct Scroll {
        var position: CGPoint
        var remaining: CGPoint
    }

    static let interval = 1.0 / 60.0
    // A nominal 60 Hz tick may arrive fractionally early. Skipping it adds a whole refresh of latency.
    private static let tickTolerance: TimeInterval = 0.0005
    private static let maximumPendingScroll = GuestInputFrame.maximumScrollDelta * 4
    private var drag: Drag?
    private var pointer: CGPoint?
    private var scroll: Scroll?
    private var lastWasPointer = false
    private var nextSendTime: TimeInterval?

    var isDragging: Bool { drag != nil }

    var hasPendingUpdate: Bool {
        if let drag { return drag.latest != drag.lastSent }
        if pointer != nil { return true }
        guard let scroll else { return false }
        return abs(scroll.remaining.x) >= 1 || abs(scroll.remaining.y) >= 1
    }

    mutating func beginDrag(at point: CGPoint) -> GuestInputFrame? {
        guard drag == nil else { return nil }
        discardPointer()
        drag = Drag(lastSent: point, latest: point)
        return .beginDrag(x: Double(point.x), y: Double(point.y))
    }

    mutating func movePointer(to point: CGPoint) {
        if drag == nil { pointer = point }
    }

    mutating func discardPointer() { pointer = nil }

    mutating func takePointerUpdate() -> GuestInputFrame? {
        guard let pointer else { return nil }
        self.pointer = nil
        return .movePointer(x: pointer.x, y: pointer.y)
    }

    mutating func moveDrag(to point: CGPoint) {
        drag?.latest = point
    }

    private mutating func takeDragUpdate() -> GuestInputFrame? {
        guard let drag, drag.latest != drag.lastSent else { return nil }
        self.drag?.lastSent = drag.latest
        return .moveDrag(x: Double(drag.latest.x), y: Double(drag.latest.y))
    }

    mutating func finishDrag() -> [GuestInputFrame] {
        guard let drag else { return [] }
        self.drag = nil
        let x = Double(drag.latest.x)
        let y = Double(drag.latest.y)
        let release = GuestInputFrame.endDrag(x: x, y: y)
        return drag.latest == drag.lastSent ? [release] : [.moveDrag(x: x, y: y), release]
    }

    mutating func accumulateScroll(at point: CGPoint, delta: CGPoint) {
        guard drag == nil, delta.x.isFinite, delta.y.isFinite else { return }
        let old = scroll?.remaining ?? .zero
        let limit = Self.maximumPendingScroll
        scroll = Scroll(position: point, remaining: CGPoint(
            x: min(limit, max(-limit, old.x + delta.x)),
            y: min(limit, max(-limit, old.y + delta.y))
        ))
    }

    mutating func discardScroll() {
        scroll = nil
    }

    mutating func finishScroll() -> GuestInputFrame? {
        defer { discardScroll() }
        return takeScroll()
    }

    mutating func takeUpdate(at timestamp: TimeInterval) -> GuestInputFrame? {
        guard hasPendingUpdate else { return nil }
        if let due = nextSendTime, timestamp + Self.tickTolerance < due { return nil }
        nextSendTime = timestamp + Self.interval
        if let movement = takeDragUpdate() { return movement }
        // A mouse can move while its wheel is turning. Preserve both inputs within one 60 Hz budget.
        if lastWasPointer, let wheel = takeScroll() {
            lastWasPointer = false
            return wheel
        }
        if let movement = takePointerUpdate() {
            lastWasPointer = true
            return movement
        }
        return takeScroll()
    }

    func delayUntilNextUpdate(at timestamp: TimeInterval) -> Duration {
        .seconds(max(0, (nextSendTime ?? timestamp) - timestamp))
    }

    private mutating func takeScroll() -> GuestInputFrame? {
        guard let scroll else { return nil }
        let limit = GuestInputFrame.maximumScrollDelta
        let dx = min(limit, max(-limit, Double(scroll.remaining.x).rounded(.towardZero)))
        let dy = min(limit, max(-limit, Double(scroll.remaining.y).rounded(.towardZero)))
        guard dx != 0 || dy != 0 else { return nil }
        self.scroll?.remaining.x -= dx
        self.scroll?.remaining.y -= dy
        return .scroll(x: Double(scroll.position.x), y: Double(scroll.position.y), deltaX: dx, deltaY: dy)
    }
}

/// Keep the newest contact positions while the next sample is waiting for its time slot.
/// Release includes the final measured movement even for a swipe shorter than one interval.
struct ScreenTrackpadUpdates {
    private var last: [TrackpadContact]?
    private var pending: TrackpadContactFrame?
    private var nextUpdate: TimeInterval = 0
    var hasActiveContacts: Bool { last != nil }
    var hasPendingUpdate: Bool { pending != nil }

    func delayUntilNextUpdate(at time: TimeInterval) -> Duration {
        .seconds(max(0, nextUpdate - time))
    }

    mutating func accept(_ frame: TrackpadContactFrame, at time: TimeInterval) -> [TrackpadContactFrame] {
        switch frame.phase {
        case .began:
            guard last == nil else { return [] }
            last = frame.contacts
            nextUpdate = time + 1.0 / 30
            return [frame]
        case .moved:
            guard let last else { return [] }
            pending = frame.contacts == last ? nil : frame
            return takeUpdate(at: time).map { [$0] } ?? []
        case .ended, .cancelled:
            guard last != nil else { return [] }
            defer { self = Self() }
            if frame.phase == .ended, let pending { return [pending, frame] }
            return [frame]
        }
    }

    mutating func takeUpdate(at time: TimeInterval) -> TrackpadContactFrame? {
        guard let pending, time >= nextUpdate else { return nil }
        last = pending.contacts
        self.pending = nil
        nextUpdate = time + 1.0 / 30
        return pending
    }
}
