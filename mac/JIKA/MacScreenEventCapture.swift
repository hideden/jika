import AppKit
import Carbon.HIToolbox

enum MacScreenCaptureStatus {
    case idle, active, appEventsOnly
}

/// Track travel while all fingers are down and emit once, after a normal lift.
struct MacScreenTrackpadSwipe {
    private var origins: [AnyHashable: CGPoint]?
    private var exceededFingerCount = false
    private var action: ScreenSystemAction?
    private(set) var hasMultipleFingers = false

    mutating func track(_ points: [AnyHashable: CGPoint]) {
        if points.count >= 3 { hasMultipleFingers = true }
        if points.count > 3 {
            origins = nil
            action = nil
            exceededFingerCount = true
        }
        guard !exceededFingerCount, action == nil, points.count == 3 else { return }
        if origins == nil { origins = points }
        else { measureTravel(in: points) }
    }

    private mutating func measureTravel(in points: [AnyHashable: CGPoint]) {
        guard action == nil, let origins, points.count == origins.count else { return }
        let deltas = origins.compactMap { id, start -> CGPoint? in
            guard let end = points[id] else { return nil }
            return CGPoint(x: end.x - start.x, y: end.y - start.y)
        }
        guard deltas.count == origins.count else { return }
        let sum = deltas.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let count = CGFloat(deltas.count)
        let travel = CGPoint(x: sum.x / count, y: sum.y / count)
        // Trackpad coordinates are 72 points per inch. About 7 mm of group travel
        // is enough, provided each finger moved in that direction (not a pinch).
        guard let direction = ScreenSystemAction.swipe(for: travel, minimumTravel: 20) else { return }
        let together = deltas.allSatisfy { delta in
            switch direction {
            case .missionControl: delta.y <= -5
            case .nextDesktop: delta.x <= -5
            case .previousDesktop: delta.x >= 5
            }
        }
        if together { action = direction }
    }

    mutating func ended(at points: [AnyHashable: CGPoint], remaining: Int) -> ScreenSystemAction? {
        if points.count > 3 { track(points) }
        measureTravel(in: points)
        // Resting contacts can end and begin again while other fingers are lifting.
        // Keep a qualified swipe until the entire sequence ends.
        origins = nil
        guard remaining == 0 else { return nil }
        defer { self = Self() }
        return action
    }
}

/// Keep contact IDs stable for the receiver, including when two fingers cross.
struct MacDirectTrackpadSwipe {
    private var identities: [AnyHashable] = []
    private(set) var hasMultipleFingers = false
    var isActive: Bool { !identities.isEmpty }

    mutating func sample(_ points: [AnyHashable: CGPoint], remainingAfterLift: Int?) -> [TrackpadContactFrame] {
        let wasActive = isActive
        if !hasMultipleFingers, points.count >= 3 {
            hasMultipleFingers = true
            if points.count == 3, remainingAfterLift == nil { identities = Array(points.keys) }
        }
        guard isActive else { return [] }
        if points.count > 3 || points.keys.contains(where: { !identities.contains($0) }) {
            identities = []
            return [.init(phase: .cancelled, contacts: [])]
        }
        let contacts = identities.enumerated().compactMap { index, identity -> TrackpadContact? in
            guard let p = points[identity] else { return nil }
            return TrackpadContact(id: UInt8(index), x: p.x, y: p.y)
        }
        var frames = [TrackpadContactFrame]()
        if contacts.count == 3 {
            frames.append(.init(phase: wasActive ? .moved : .began, contacts: contacts))
        }
        if remainingAfterLift != nil || contacts.count < 3 {
            identities = []
            frames.append(.init(phase: .ended, contacts: []))
        }
        return frames
    }
}

/// Installed on the main run loop only while a foreground viewer owns keyboard focus.
@MainActor
final class MacScreenShortcutTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var swallowedKeys = Set<CGKeyCode>()
    var forward: ((CGEventType, CGEvent) -> Bool)?
    var interrupted: (() -> Void)?

    func start() -> Bool {
        if port != nil { return true }
        guard GuestScreenInput.isTrusted else { return false }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<MacScreenShortcutTap>.fromOpaque(info).takeUnretainedValue()
            let handled = MainActor.assumeIsolated { tap.handle(type, event) }
            return handled ? nil : Unmanaged.passUnretained(event)
        }
        // Some macOS configurations allow only the login-session tap.
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            guard let port = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: mask, callback: callback,
                                               userInfo: Unmanaged.passUnretained(self).toOpaque()) else { continue }
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
                CFMachPortInvalidate(port)
                continue
            }
            self.port = port
            self.source = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            return true
        }
        return false
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            swallowedKeys.removeAll()
            interrupted?()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        // GuestScreenInput may be injecting events on this Mac for another session.
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(ProcessInfo.processInfo.processIdentifier)
        else { return false }
        let code = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp { return swallowedKeys.remove(code) != nil }
        guard forward?(type, event) == true else { return false }
        if type == .keyDown { swallowedKeys.insert(code) }
        return true
    }

    func stop() {
        if let port { CFMachPortInvalidate(port) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        port = nil
        source = nil
        swallowedKeys.removeAll()
    }
}
