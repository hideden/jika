import AppKit
import ApplicationServices
import Carbon.HIToolbox
import WebKit

@MainActor
final class GuestScreenInput {
    enum PointerAction {
        case move, click, doubleClick, secondaryClick, middleClick, backClick, forwardClick, down, drag, up
        case rightDown, rightDrag, rightUp
    }

    enum Event {
        case pointer(PointerAction, CGPoint, modifiers: [GuestInputFrame.Modifier])
        case scroll(CGPoint, horizontal: Int32, vertical: Int32, modifiers: [GuestInputFrame.Modifier])
        case text(String, pid_t?)
        case key(GuestInputFrame.Key, [GuestInputFrame.Modifier], pid_t?)
        case physicalKey(GuestInputFrame.Key, down: Bool, flags: [GuestInputFrame.Modifier], focusedPID: pid_t?)
        case systemShortcut(MacScreenShortcut, focusedPID: pid_t?)
        case modifier(GuestInputFrame.Modifier, down: Bool, flags: [GuestInputFrame.Modifier])
    }

    enum Rejection: String {
        case missingGrant = "grant-missing"
        case accessibilityDenied = "accessibility-denied"
        case inactiveSession = "session-inactive"
        case displayGeometry = "display-geometry"
        case invalidFrame = "invalid-frame"
        case invalidGestureState = "invalid-gesture-state"
        case focusUnavailable = "focus-unavailable"
        case eventSourceUnavailable = "event-source-unavailable"
        case eventCreationFailed = "event-creation-failed"
        case inputInUse = "input-in-use"
        case jikaControlBlocked = "jika-control-blocked"
    }

    enum HandlingResult: Equatable {
        case applied
        case temporarilyUnavailable(Rejection)
        case revoked(Rejection)
    }

    enum Destination: Equatable {
        case desktop
        // The PID identifies the observed focus. Quartz delivers these events to the session.
        case sessionKeyboard(focusedPID: pid_t?)
        case localTerminal(WKWebView)
        case localWindow(NSWindow)

        var keyboardPID: pid_t? {
            switch self {
            case .sessionKeyboard(let pid): return pid
            case .localTerminal, .localWindow: return ProcessInfo.processInfo.processIdentifier
            default: return nil
            }
        }
    }

    struct Environment {
        let isTrusted: () -> Bool
        let sessionIsActive: () -> Bool
        let bounds: (CGDirectDisplayID) -> CGRect?
        let keyboardDestination: (CGRect) -> Destination?
        let post: (Event, Destination) -> Rejection?
        var shortcut: (ScreenSystemAction) -> MacScreenShortcut? = { MacScreenShortcutPreferences.shortcut(for: $0) }
        var isEnabledSystemShortcut: (MacScreenShortcut) -> Bool = { _ in false }
        var blocksLocalControl: () -> Bool = { false }
        var pointerTargetsLocalApplication: (CGPoint) -> Bool = { _ in false }
        var cursorLocation: () -> CGPoint? = { CGEvent(source: nil)?.location }
        var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var waitForDragStep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
        var openTrackpad: () -> DirectTrackpad? = { nil }
    }

    struct DirectTrackpad {
        let send: ([TrackpadContact]) throws -> Void
        let close: () -> Void

        static func open() -> Self? {
            #if DEBUG && JIKA_EXPERIMENTAL_TRACKPAD
            guard let device = try? MacVirtualTrackpad.open() else { return nil }
            return Self(send: { contacts in
                try device.send(contacts.map { .init(id: $0.id, x: $0.x, y: $0.y) })
            }, close: { device.close() })
            #else
            return nil
            #endif
        }
    }

    private struct Drag {
        var position: CGPoint
        let modifiers: [GuestInputFrame.Modifier]
        let startedInLocalApplication: Bool
        var lastMoveTime: TimeInterval?
    }

    private let environment: Environment
    private var display: GuestScreenDisplay?
    private var drag: Drag?
    private var dragCompletion: Task<Void, Never>?
    private var trackpad: DirectTrackpad?
    private var trackpadContactCount = 0
    private var hasTrackpadContacts: Bool { trackpadContactCount > 0 }
    var onDirectSwipesUnavailable: (() -> Void)?
    private var lastHandlingResult: HandlingResult?
    // A held drag, modifier, or trackpad gesture belongs to one viewer until released.
    private static weak var heldInputOwner: GuestScreenInput?
    private var heldModifiers = Set<GuestInputFrame.Modifier>()
    private var heldKeys = Set<GuestInputFrame.Key>()
    private var heldMouse: [GuestInputFrame.MouseButton: CGPoint] = [:]
    private var heldDestination: Destination?
    private var focusWatch: Task<Void, Never>?
    private var requiresNeutralControls = false

    var hasGrant: Bool { display != nil }
    var supportsDirectSwipes: Bool { trackpad != nil && grantStillValid }
    var hasHeldModifiers: Bool { !heldModifiers.isEmpty }
    var hasHeldControls: Bool { !heldKeys.isEmpty || !heldMouse.isEmpty }
    private var anotherPeerHoldsInput: Bool {
        Self.heldInputOwner.map { $0 !== self } ?? false
    }

    var grantStillValid: Bool {
        guard let display else { return false }
        return grantRejection(for: display) == nil
    }

    var canResumeInteraction: Bool { grantStillValid && !anotherPeerHoldsInput }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    convenience init() {
        let source = CGEventSource(stateID: .privateState)
        self.init(environment: Environment(
            isTrusted: { GuestScreenInput.isTrusted },
            sessionIsActive: { GuestScreenSystemSession.isActive },
            bounds: GuestScreenDisplay.activeBounds(for:),
            keyboardDestination: {
                Self.keyboardDestination(in: $0, application: NSWorkspace.shared.frontmostApplication,
                                         keyWindow: NSApp.keyWindow, modalWindow: NSApp.modalWindow)
            },
            post: { Self.post($0, to: $1, source: source) },
            isEnabledSystemShortcut: Self.isEnabledSystemShortcut,
            blocksLocalControl: { UserDefaults.standard.bool(forKey: MacScreenSharingPreferences.blockScreenControlOfJIKAKey) },
            pointerTargetsLocalApplication: Self.pointerTargetsLocalApplication(at:),
            openTrackpad: DirectTrackpad.open
        ))
    }

    init(environment: Environment) {
        self.environment = environment
    }

    func initialGrantRejection(for display: GuestScreenDisplay) -> Rejection? {
        grantRejection(for: display)
    }

    func grant(on display: GuestScreenDisplay) -> Bool {
        revoke()
        if let reason = initialGrantRejection(for: display) {
            GuestDiagnostics.record("host.control.grant-rejected.\(reason.rawValue)")
            return false
        }
        self.display = display
        trackpad = environment.openTrackpad()
        lastHandlingResult = nil
        return true
    }

    func releasePointer() {
        cancelDragCompletion()
        guard let drag else { return }
        self.drag = nil
        releaseOwnershipIfIdle()
        // This connection pressed the button, so it comes up even after the grant lapses.
        // The drag position may then be off the shared display, so release under the Mac pointer.
        let granted = display.map { grantRejection(for: $0) == nil } ?? false
        let point = granted ? drag.position : environment.cursorLocation() ?? drag.position
        _ = environment.post(.pointer(.up, point, modifiers: flags(with: drag.modifiers)), .desktop)
    }

    func releaseAllInput() {
        requiresNeutralControls = false
        if hasTrackpadContacts { _ = sendTrackpadContacts([]) }
        releasePointer()
        releaseControls(except: .init())
        releaseModifiers(except: [])
    }

    func revoke() {
        releaseAllInput()
        trackpad?.close()
        trackpad = nil
        display = nil
    }

    static func releaseHeldInput() { heldInputOwner?.releaseAllInput() }

    private func releaseOwnershipIfIdle() {
        if heldModifiers.isEmpty, !hasHeldControls, drag == nil, !hasTrackpadContacts, Self.heldInputOwner === self { Self.heldInputOwner = nil }
    }

    private func flags(with extra: [GuestInputFrame.Modifier]) -> [GuestInputFrame.Modifier] {
        let physical = Set(heldKeys.compactMap(\.modifier))
        return GuestInputFrame.Modifier.allCases.filter { heldModifiers.contains($0) || physical.contains($0) || extra.contains($0) }
    }

    private func releaseControls(except wanted: GuestInputFrame.HeldControls) {
        for button in GuestInputFrame.MouseButton.allCases where !wanted.mouse.contains(button) {
            guard let lastPoint = heldMouse.removeValue(forKey: button) else { continue }
            let action: PointerAction = button == .primary ? .up : .rightUp
            _ = environment.post(.pointer(action, environment.cursorLocation() ?? lastPoint, modifiers: flags(with: [])), .desktop)
        }
        for key in heldKeys.sorted(by: { ($0.modifier == nil ? 0 : 1) < ($1.modifier == nil ? 0 : 1) })
            where !wanted.keys.contains(key) {
            heldKeys.remove(key)
            if heldModifiers.contains(where: { $0.physicalKey == key }) { continue }
            _ = environment.post(.physicalKey(key, down: false, flags: flags(with: []), focusedPID: heldDestination?.keyboardPID), .desktop)
        }
        if !hasHeldControls {
            heldDestination = nil
            focusWatch?.cancel()
            focusWatch = nil
            releaseOwnershipIfIdle()
        }
    }

    /// A stationary finger sends no more packets. Recheck focus even if the viewer stays idle.
    private func watchHeldDestination(_ destination: Destination) {
        heldDestination = destination
        guard focusWatch == nil else { return }
        focusWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, let display = self.display else { return }
                if self.grantRejection(for: display) != nil || self.environment.keyboardDestination(display.bounds) != destination ||
                    self.blocksKeyboard(to: destination) || !self.heldMouse.isEmpty && !self.canHoldPointer(on: display) {
                    self.releaseAllInput()
                    self.requiresNeutralControls = true
                    return
                }
            }
        }
    }

    private func canHoldPointer(on display: GuestScreenDisplay) -> Bool {
        guard let point = environment.cursorLocation(), display.normalizedCursorPosition(point) != nil else { return false }
        return !blocksPointer(at: point)
    }

    private func applyControls(_ wanted: GuestInputFrame.HeldControls, on display: GuestScreenDisplay) -> HandlingResult {
        if wanted.isEmpty {
            releaseControls(except: wanted)
            requiresNeutralControls = false
            return .applied
        }
        guard !requiresNeutralControls else { return .applied }
        guard let destination = environment.keyboardDestination(display.bounds) else { return reject(.focusUnavailable) }
        if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
        if !wanted.mouse.isEmpty, drag != nil { return reject(.invalidGestureState) }
        let mousePoint = wanted.mouse.isEmpty ? nil : environment.cursorLocation()
        if !wanted.mouse.isEmpty {
            guard let mousePoint, display.normalizedCursorPosition(mousePoint) != nil else { return reject(.focusUnavailable) }
            if blocksPointer(at: mousePoint) { return reject(.jikaControlBlocked) }
        }
        releaseControls(except: wanted)
        heldDestination = destination
        // Press modifiers before keys so a simultaneous chord has the intended flags.
        for key in wanted.keys.sorted(by: { ($0.modifier == nil ? 1 : 0) < ($1.modifier == nil ? 1 : 0) })
            where !heldKeys.contains(key) {
            if !heldModifiers.contains(where: { $0.physicalKey == key }) {
                let flags = flags(with: key.modifier.map { [$0] } ?? [])
                if let failure = environment.post(.physicalKey(key, down: true, flags: flags, focusedPID: destination.keyboardPID), .desktop) {
                    return reject(failure)
                }
            }
            heldKeys.insert(key)
        }
        if let mousePoint {
            for button in wanted.mouse where heldMouse[button] == nil {
                let action: PointerAction = button == .primary ? .down : .rightDown
                if let failure = environment.post(.pointer(action, mousePoint, modifiers: flags(with: [])), .desktop) {
                    return reject(failure)
                }
                heldMouse[button] = mousePoint
            }
        }
        Self.heldInputOwner = self
        watchHeldDestination(destination)
        return .applied
    }

    private func releaseModifiers(except keep: Set<GuestInputFrame.Modifier>) {
        for modifier in GuestInputFrame.Modifier.allCases.reversed()
        where heldModifiers.contains(modifier) && !keep.contains(modifier) {
            heldModifiers.remove(modifier)
            if heldKeys.contains(modifier.physicalKey) { continue }
            _ = environment.post(.modifier(modifier, down: false, flags: flags(with: [])), .desktop)
        }
        releaseOwnershipIfIdle()
    }

    private func applyHeldModifiers(_ desired: Set<GuestInputFrame.Modifier>) -> Rejection? {
        releaseModifiers(except: desired)
        for modifier in GuestInputFrame.Modifier.allCases where desired.contains(modifier) && !heldModifiers.contains(modifier) {
            if !heldKeys.contains(modifier.physicalKey),
               let reason = environment.post(.modifier(modifier, down: true, flags: flags(with: [modifier])), .desktop) {
                return reason
            }
            heldModifiers.insert(modifier)
            Self.heldInputOwner = self
        }
        return nil
    }

    @discardableResult
    func handle(_ frame: GuestInputFrame) -> HandlingResult {
        guard let display else { return .revoked(.missingGrant) }
        guard frame.isValid else { return reject(.invalidFrame) }
        if case .heldControls(let wanted) = frame, wanted.isEmpty { return applyControls(wanted, on: display) }
        if case .heldModifiers(let requested) = frame, Set(requested).isSubset(of: heldModifiers) {
            releaseModifiers(except: Set(requested))
            if hasTrackpadContacts, let reason = grantRejection(for: display) { return reject(reason) }
            return .applied
        }
        if let reason = grantRejection(for: display) { return reject(reason) }
        if anotherPeerHoldsInput { return reject(.inputInUse) }
        if let heldDestination, environment.keyboardDestination(display.bounds) != heldDestination {
            let result = reject(.focusUnavailable)
            requiresNeutralControls = true
            return result
        }
        if hasTrackpadContacts {
            guard case .trackpad = frame else { return reject(.invalidGestureState) }
        }

        switch frame {
        case .heldControls(let wanted): return applyControls(wanted, on: display)
        case .trackpad(let sample): return handleTrackpad(sample, on: display)
        case .wakeDisplay:
            return reject(.invalidFrame) // The capture session handles wake requests without posting input.
        case .heldModifiers(let requested):
            guard let destination = environment.keyboardDestination(display.bounds) else { return reject(.focusUnavailable) }
            if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
            if let reason = applyHeldModifiers(Set(requested)) { return reject(reason) }
            return .applied
        case .modifiedPointer(.beginDrag, let x, let y, let modifiers):
            return handleDrag(.down, x: x, y: y, display: display, modifiers: modifiers)
        case .movePointer(let x, let y), .click(let x, let y), .doubleClick(let x, let y), .secondaryClick(let x, let y),
             .modifiedPointer(_, let x, let y, _):
            if drag != nil {
                // A late hover sample must not interrupt a held mouse button.
                if case .movePointer = frame { return .applied }
                return reject(.invalidGestureState)
            }
            guard let point = display.point(x: x, y: y) else { return reject(.displayGeometry) }
            let action: PointerAction
            switch frame {
            case .movePointer: action = heldMouse[.primary] != nil ? .drag : heldMouse[.secondary] != nil ? .rightDrag : .move
            case .doubleClick, .modifiedPointer(.doubleClick, _, _, _): action = .doubleClick
            case .secondaryClick, .modifiedPointer(.secondaryClick, _, _, _): action = .secondaryClick
            case .modifiedPointer(.middleClick, _, _, _): action = .middleClick
            case .modifiedPointer(.backClick, _, _, _): action = .backClick
            case .modifiedPointer(.forwardClick, _, _, _): action = .forwardClick
            default: action = .click
            }
            if !heldMouse.isEmpty {
                guard case .movePointer = frame else { return reject(.invalidGestureState) }
            }
            var modifiers = flags(with: [])
            if case .modifiedPointer(_, _, _, let momentary) = frame { modifiers = flags(with: momentary) }
            return dispatch(.pointer(action, point, modifiers: modifiers), to: .desktop)
        case .beginDrag(let x, let y): return handleDrag(.down, x: x, y: y, display: display)
        case .moveDrag(let x, let y): return handleDrag(.drag, x: x, y: y, display: display)
        case .endDrag(let x, let y): return handleDrag(.up, x: x, y: y, display: display)
        case .scroll(_, _, let deltaX, let deltaY):
            guard drag == nil else { return reject(.invalidGestureState) }
            // A wheel scrolls under the Mac pointer. Fingers on the viewer only supply the deltas.
            guard let point = environment.cursorLocation(), display.normalizedCursorPosition(point) != nil else {
                return reject(.focusUnavailable)
            }
            let horizontal = Int32(deltaX.rounded())
            let vertical = Int32(deltaY.rounded())
            guard horizontal != 0 || vertical != 0 else { return reject(.invalidFrame) }
            return dispatch(.scroll(point, horizontal: horizontal, vertical: vertical, modifiers: flags(with: [])), to: .desktop)
        case .text(let text):
            guard drag == nil else { return reject(.invalidGestureState) }
            guard let destination = environment.keyboardDestination(display.bounds) else { return reject(.focusUnavailable) }
            if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
            return dispatch(.text(text, destination.keyboardPID), to: destination)
        case .systemAction(let action):
            guard let shortcut = environment.shortcut(action) else { return .applied }
            guard drag == nil else { return reject(.invalidGestureState) }
            guard let destination = environment.keyboardDestination(display.bounds) else { return reject(.focusUnavailable) }
            if blocksKeyboard(to: destination) && !environment.isEnabledSystemShortcut(shortcut) {
                return reject(.jikaControlBlocked)
            }
            // A shortcut belongs to the host. Latched viewer modifiers must not change its meaning.
            let previous = heldModifiers
            if let reason = applyHeldModifiers(Set(shortcut.modifiers)) { return reject(reason) }
            let result = dispatch(.systemShortcut(shortcut, focusedPID: destination.keyboardPID), to: .desktop)
            guard result == .applied else { return result }
            if let reason = applyHeldModifiers(previous) { return reject(reason) }
            return .applied
        case .key(let key, let modifiers):
            if heldKeys.contains(key) || heldModifiers.contains(where: { $0.physicalKey == key }) { return .applied }
            guard let destination = environment.keyboardDestination(display.bounds) else { return reject(.focusUnavailable) }
            let effective = flags(with: modifiers)
            if let modifier = key.modifier {
                if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
                let down = Event.physicalKey(key, down: true, flags: flags(with: modifiers + [modifier]), focusedPID: destination.keyboardPID)
                let result = dispatch(down, to: .desktop)
                guard result == .applied else { return result }
                return dispatch(.physicalKey(key, down: false, flags: effective, focusedPID: destination.keyboardPID), to: .desktop)
            }
            if Self.isSystemShortcut(key, modifiers: effective) {
                let previous = heldModifiers
                if let reason = applyHeldModifiers(Set(effective)) { return reject(reason) }
                defer { releaseModifiers(except: previous) }
                return dispatch(.key(key, effective, destination.keyboardPID), to: .desktop)
            }
            if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
            return dispatch(.key(key, effective, destination.keyboardPID), to: destination)
        }
    }

    private func handleTrackpad(_ sample: TrackpadContactFrame, on display: GuestScreenDisplay) -> HandlingResult {
        guard trackpad != nil else { return reject(.invalidGestureState) }
        switch sample.phase {
        case .ended, .cancelled:
            guard hasTrackpadContacts else { return .applied }
        case .began, .moved:
            let expectedPhase: TrackpadContactFrame.Phase = hasTrackpadContacts ? .moved : .began
            guard sample.phase == expectedPhase, !hasTrackpadContacts || sample.contacts.count == trackpadContactCount,
                  drag == nil, heldModifiers.isEmpty, !hasHeldControls else {
                return reject(.invalidGestureState)
            }
            guard let cursor = environment.cursorLocation(), display.normalizedCursorPosition(cursor) != nil else {
                return reject(.focusUnavailable)
            }
            if environment.blocksLocalControl() {
                guard let pid = environment.keyboardDestination(display.bounds)?.keyboardPID else {
                    return reject(.focusUnavailable)
                }
                if pid == ProcessInfo.processInfo.processIdentifier || environment.pointerTargetsLocalApplication(cursor) {
                    return reject(.jikaControlBlocked)
                }
            }
        }
        return sendTrackpadContacts(sample.contacts) ? .applied : reject(.eventCreationFailed)
    }

    private func sendTrackpadContacts(_ contacts: [TrackpadContact]) -> Bool {
        guard let trackpad else { return false }
        do {
            try trackpad.send(contacts)
            trackpadContactCount = contacts.count
            if hasTrackpadContacts { Self.heldInputOwner = self } else { releaseOwnershipIfIdle() }
            return true
        } catch {
            // Removing the HID device also releases touches when a liftoff report itself fails.
            self.trackpad = nil
            trackpadContactCount = 0
            trackpad.close()
            releaseOwnershipIfIdle()
            onDirectSwipesUnavailable?()
            return false
        }
    }

    private func handleDrag(_ action: PointerAction, x: Double, y: Double, display: GuestScreenDisplay,
                            modifiers: [GuestInputFrame.Modifier] = []) -> HandlingResult {
        if !heldMouse.isEmpty { return reject(.invalidGestureState) }
        if action != .down && drag == nil { return .applied }
        if action == .down && drag != nil { return reject(.invalidGestureState) }
        guard let point = display.point(x: x, y: y) else { return reject(.displayGeometry) }

        let wasInterpolating = dragCompletion != nil
        let currentFlags = flags(with: drag?.modifiers ?? modifiers)
        cancelDragCompletion()
        if action == .drag, let drag {
            let now = environment.uptime()
            let gap = drag.lastMoveTime.map { now - $0 } ?? 0
            // Spread a late reported move over a few refreshes. Never extrapolate
            // past the received position or interpolate across a longer pause.
            let steps: Int
            if hypot(point.x - drag.position.x, point.y - drag.position.y) < 4 {
                steps = 1
            } else {
                switch gap {
                case 0.024..<0.050: steps = 2
                case 0.050...0.180: steps = 3
                default: steps = 1
                }
            }
            let position = Self.dragPosition(from: drag.position, to: point, step: 1, of: steps)
            let result = dispatch(.pointer(.drag, position, modifiers: currentFlags), to: .desktop)
            guard result == .applied else { return result }
            self.drag?.position = position
            self.drag?.lastMoveTime = now
            if steps > 1 { scheduleDragCompletion(from: drag.position, to: point, steps: steps, startTime: now) }
            return .applied
        }

        if action == .up, wasInterpolating, drag?.position != point {
            let result = dispatch(.pointer(.drag, point, modifiers: currentFlags), to: .desktop)
            guard result == .applied else { return result }
        }
        let result = dispatch(.pointer(action, point, modifiers: currentFlags), to: .desktop)
        if result == .applied {
            drag = action == .up ? nil : Drag(position: point, modifiers: modifiers,
                                              startedInLocalApplication: environment.pointerTargetsLocalApplication(point))
            if drag != nil { Self.heldInputOwner = self } else { releaseOwnershipIfIdle() }
        }
        return result
    }

    private static func dragPosition(from start: CGPoint, to end: CGPoint, step: Int, of steps: Int) -> CGPoint {
        guard step < steps else { return end }
        let fraction = CGFloat(step) / CGFloat(steps)
        return CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
    }

    private func scheduleDragCompletion(from start: CGPoint, to end: CGPoint, steps: Int, startTime: TimeInterval) {
        let interval: TimeInterval = 0.014
        let deadline = startTime + Double(steps - 1) * interval
        dragCompletion = Task { [weak self, uptime = environment.uptime, wait = environment.waitForDragStep] in
            for step in 2...steps {
                let remaining = startTime + Double(step - 1) * interval - uptime()
                if remaining > 0 {
                    do { try await wait(remaining) } catch { return }
                }
                guard !Task.isCancelled, let self else { return }
                // If the actor was busy, go straight to the final real point
                // instead of posting two stale movements in the same refresh.
                if step != steps && uptime() >= deadline - interval / 2 { continue }
                let position = Self.dragPosition(from: start, to: end, step: step, of: steps)
                guard postDragStep(at: position) else { return }
                if step == steps { dragCompletion = nil }
            }
        }
    }

    private func postDragStep(at point: CGPoint) -> Bool {
        guard let display, drag != nil else { return false }
        guard !anotherPeerHoldsInput else { _ = reject(.inputInUse); return false }
        if let reason = grantRejection(for: display) {
            _ = reject(reason)
            return false
        }
        guard dispatch(.pointer(.drag, point, modifiers: flags(with: drag?.modifiers ?? [])), to: .desktop) == .applied else { return false }
        drag?.position = point
        return true
    }

    private func cancelDragCompletion() {
        dragCompletion?.cancel()
        dragCompletion = nil
    }

    private func blocksKeyboard(to destination: Destination) -> Bool {
        environment.blocksLocalControl() && destination.keyboardPID == ProcessInfo.processInfo.processIdentifier
    }

    private func blocksPointer(at point: CGPoint) -> Bool {
        environment.blocksLocalControl() && (drag?.startedInLocalApplication == true ||
            environment.pointerTargetsLocalApplication(point))
    }

    private func grantRejection(for display: GuestScreenDisplay) -> Rejection? {
        guard environment.isTrusted() else { return .accessibilityDenied }
        guard environment.sessionIsActive() else { return .inactiveSession }
        guard environment.bounds(display.id) == display.bounds else { return .displayGeometry }
        return nil
    }

    private func dispatch(_ event: Event, to destination: Destination) -> HandlingResult {
        switch event {
        case .pointer(_, let point, _), .scroll(let point, _, _, _):
            if blocksPointer(at: point) { return reject(.jikaControlBlocked) }
        default: break
        }
        if let reason = environment.post(event, destination) { return reject(reason) }
        if lastHandlingResult != .applied { GuestDiagnostics.record("host.input.submitted") }
        lastHandlingResult = .applied
        return .applied
    }

    private func reject(_ reason: Rejection) -> HandlingResult {
        let result: HandlingResult
        switch reason {
        case .missingGrant, .accessibilityDenied, .inactiveSession, .displayGeometry, .eventSourceUnavailable:
            revoke()
            result = .revoked(reason)
        default:
            releaseAllInput()
            result = .temporarilyUnavailable(reason)
        }
        if lastHandlingResult != result {
            GuestDiagnostics.record("host.input.skipped.\(reason.rawValue)")
        }
        lastHandlingResult = result
        return result
    }

    private static func isSystemShortcut(_ key: GuestInputFrame.Key, modifiers: [GuestInputFrame.Modifier]) -> Bool {
        let flags = Set(modifiers)
        switch key {
        case .tab: return flags == [.command] || flags == [.command, .shift]
        case .space: return flags == [.command] || flags == [.control] || flags == [.control, .option]
        case .upArrow: return flags == [.control]
        case .escape: return flags == [.command, .option]
        default: return false
        }
    }

    /// A host-assigned chord may pass JIKA's self-control guard only when macOS registers
    /// the chord as a system shortcut. The public list gives chords, not their action names.
    private static func isEnabledSystemShortcut(_ shortcut: MacScreenShortcut) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let list,
              let entries = list.takeRetainedValue() as? [[String: Any]] else { return false }
        let required = shortcut.modifiers.reduce(into: 0) { flags, modifier in
            switch modifier {
            case .control: flags |= controlKey
            case .option: flags |= optionKey
            case .shift: flags |= shiftKey
            case .command: flags |= cmdKey
            }
        }
        // Carbon includes the intrinsic Fn bit for arrows and function keys.
        let key = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState),
                          virtualKey: shortcut.keyCode, keyDown: true)
        let intrinsicFn = key?.flags.contains(.maskSecondaryFn) == true ? kEventKeyModifierFnMask : 0
        return entries.contains { entry in
            guard entry[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  entry[kHISymbolicHotKeyCode as String] as? Int == Int(shortcut.keyCode),
                  let modifiers = entry[kHISymbolicHotKeyModifiers as String] as? Int else { return false }
            return modifiers == required || modifiers == (required | intrinsicFn)
        }
    }

    static func keyboardDestination(in bounds: CGRect, application: NSRunningApplication?,
                                    keyWindow: NSWindow?, modalWindow: NSWindow?) -> Destination? {
        let pid = application.flatMap { $0.isTerminated ? nil : $0.processIdentifier }
        let screens = NSScreen.screens
        let sharesOnlyScreen = screens.count == 1 && screens.first.map { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayBounds(id) == bounds
        } == true
        if pid == ProcessInfo.processInfo.processIdentifier, var window = modalWindow ?? keyWindow {
            while let sheet = window.attachedSheet { window = sheet }
            if window.isOnSharedDisplay(bounds) {
                if let workspace = window as? UnifiedWorkspaceWindow, let web = workspace.focusedLocalTerminal(in: bounds) {
                    return .localTerminal(web)
                }
                return .localWindow(window)
            }
        }
        // With a single shared screen, macOS can route keys even for system UI
        // that does not expose a focused window through Accessibility.
        if sharesOnlyScreen { return .sessionKeyboard(focusedPID: pid) }
        guard let pid else { return nil }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.15)
        let focused = accessibilityElement(kAXFocusedWindowAttribute, from: element) ??
            accessibilityElement(kAXFocusedUIElementAttribute, from: element)
        guard let focused, elementPID(focused) == pid,
              let frame = windowFrame(focused), bounds.intersects(frame),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return .sessionKeyboard(focusedPID: pid)
    }

    static func pointerTargetsLocalApplication(at point: CGPoint) -> Bool {
        // Quartz's global y axis is reversed relative to AppKit's primary screen.
        guard let primary = NSScreen.screens.first else { return true }
        let screenPoint = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
        let number = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
        if number > 0, NSApp.window(withWindowNumber: number) != nil { return true }
        if (NSApp.delegate as? JIKAAppDelegate)?.statusItemContains(screenPoint) == true { return true }

        let inMenuBar = NSScreen.screens.contains { screen in
            screen.frame.contains(screenPoint) && screenPoint.y >= screen.frame.maxY - NSStatusBar.system.thickness
        }
        let localFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        if inMenuBar && localFrontmost,
           NSApp.mainMenu?.items.contains(where: { !$0.isHidden && $0.accessibilityFrame().contains(screenPoint) }) == true {
            return true
        }
        // Normal external windows cannot be our menu. Skip cross-process AX
        // calls for routine movement over those windows.
        if !inMenuBar, number > 0,
           let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]])?.first,
           let owner = info[kCGWindowOwnerPID as String] as? pid_t,
           let level = info[kCGWindowLayer as String] as? Int {
            if owner == ProcessInfo.processInfo.processIdentifier { return true }
            if level < CGWindowLevelForKey(.mainMenuWindow) { return false }
        }
        // The system can host menu-bar items and popup menus on an app's behalf.
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
           let element, let pid = elementPID(element) {
            return pid == ProcessInfo.processInfo.processIdentifier
        }
        return inMenuBar && localFrontmost
    }

    private static func windowFrame(_ window: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = accessibilityValue(kAXPositionAttribute, from: window),
              let dimensions = accessibilityValue(kAXSizeAttribute, from: window),
              AXValueGetValue(position, .cgPoint, &origin),
              AXValueGetValue(dimensions, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func accessibilityValue(_ attribute: String, from element: AXUIElement) -> AXValue? {
        guard let value = Self.attribute(attribute, from: element), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXValue.self)
    }

    private static func accessibilityElement(_ attribute: String, from element: AXUIElement) -> AXUIElement? {
        guard let value = Self.attribute(attribute, from: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func attribute(_ attribute: String, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private static func elementPID(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid > 0 ? pid : nil
    }

    private static func post(_ event: Event, to destination: Destination, source: CGEventSource?) -> Rejection? {
        guard let source else { return .eventSourceUnavailable }
        guard AXIsProcessTrusted() else { return .accessibilityDenied }
        // Release only keys this connection held, even if the session is changing.
        if case .modifier(let modifier, false, let remaining) = event {
            return postModifier(modifier, down: false, flags: remaining, source: source) ? nil : .eventCreationFailed
        }
        if case .physicalKey(let key, false, let flags, _) = event {
            return postPhysicalKey(key, down: false, flags: flags, source: source)
        }
        if case .pointer(let action, let point, let flags) = event, action == .up || action == .rightUp {
            guard let releases = pointerEvents(for: action, at: point, source: source, flags: modifierFlags(flags))
            else { return .eventCreationFailed }
            for release in releases { release.post(tap: .cghidEventTap) }
            return nil
        }
        guard GuestScreenSystemSession.isActive else { return .inactiveSession }
        // Only JIKA's own editor needs its local input adapter. External input
        // goes through Quartz so macOS decides where and whether to deliver it.
        switch destination {
        case .localWindow(let window):
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            else { return .focusUnavailable }
            if !IsSecureEventInputEnabled() { return send(event, toLocalWindow: window, source: source) }
        case .localTerminal(let web):
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            else { return .focusUnavailable }
            if !IsSecureEventInputEnabled() { return send(event, toFocusedTerminal: web, source: source) }
        case .desktop, .sessionKeyboard:
            break
        }
        switch event {
        case .pointer(let action, let point, let modifiers):
            guard let events = pointerEvents(for: action, at: point, source: source, flags: modifierFlags(modifiers)) else {
                return .eventCreationFailed
            }
            for event in events { event.post(tap: .cghidEventTap) }
        case .scroll(let point, let horizontal, let vertical, let modifiers):
            guard let scroll = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                       wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return .eventCreationFailed }
            scroll.location = point
            scroll.flags = modifierFlags(modifiers)
            scroll.post(tap: .cghidEventTap)
        case .text(let text, let pid):
            guard destination != .desktop, destination.keyboardPID == pid else { return .focusUnavailable }
            return postText(text, focusedPID: pid, source: source)
        case .key(let key, let modifiers, let pid):
            guard destination == .desktop ? isSystemShortcut(key, modifiers: modifiers) : destination.keyboardPID == pid
            else { return .focusUnavailable }
            return postKey(key.virtualCode, flags: modifierFlags(modifiers), focusedPID: pid, source: source)
        case .physicalKey(let key, let down, let flags, let pid):
            guard destination == .desktop, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            else { return .focusUnavailable }
            return postPhysicalKey(key, down: down, flags: flags, source: source)
        case .systemShortcut(let shortcut, let pid):
            guard destination == .desktop else { return .focusUnavailable }
            return postKey(shortcut.keyCode, flags: shortcut.flags, focusedPID: pid, source: source)
        case .modifier(let modifier, let down, let flags):
            guard destination == .desktop else { return .focusUnavailable }
            return postModifier(modifier, down: down, flags: flags, source: source) ? nil : .eventCreationFailed
        }
        return nil
    }

    static func send(_ event: Event, toFocusedTerminal web: WKWebView, source: CGEventSource) -> Rejection? {
        switch event {
        case .text(let text, _):
            web.callAsyncJavaScript("peerTerminal.insertScreenText(text)", arguments: ["text": text],
                                    in: nil, in: .page, completionHandler: nil)
        case .key(let key, let modifiers, _):
            if modifiers == [.command] {
                switch key {
                case .c: web.copyTerminalSelection(); return nil
                case .v: web.pasteIntoTerminal(); return nil
                default: break
                }
            }
            guard let window = web.window else { return .focusUnavailable }
            return send(event, toLocalWindow: window, source: source)
        default: return .focusUnavailable
        }
        return nil
    }

    static func send(_ event: Event, toLocalWindow window: NSWindow, source: CGEventSource) -> Rejection? {
        let code: CGKeyCode
        let flags: CGEventFlags
        let committedText: String?
        switch event {
        case .text(let text, _):
            if let editor = window.firstResponder as? NSTextInputClient {
                editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                return nil
            }
            code = 0
            flags = []
            committedText = text
        case .key(let key, let modifiers, _):
            code = key.virtualCode
            flags = modifierFlags(modifiers)
            committedText = nil
        default: return .focusUnavailable
        }
        for down in [true, false] {
            guard let cg = keyboardEvent(code, down: down, flags: flags, source: source) else { return .eventCreationFailed }
            guard let base = NSEvent(cgEvent: cg),
                  let key = NSEvent.keyEvent(with: base.type, location: .zero, modifierFlags: base.modifierFlags,
                                             timestamp: base.timestamp, windowNumber: window.windowNumber, context: nil,
                                             characters: committedText ?? base.characters ?? "",
                                             charactersIgnoringModifiers: committedText ?? base.charactersIgnoringModifiers ?? "",
                                             isARepeat: false, keyCode: code) else { return .eventCreationFailed }
            if down, committedText == nil, window.performKeyEquivalent(with: key) { return nil }
            if down, key.modifierFlags.contains(.command), NSApp.keyWindow === window,
               NSApp.mainMenu?.performKeyEquivalent(with: key) == true { return nil }
            window.sendEvent(key)
        }
        return nil
    }

    static func pointerEvents(for action: PointerAction, at point: CGPoint, source: CGEventSource,
                              flags: CGEventFlags = []) -> [CGEvent]? {
        let sequence: [(type: CGEventType, clickCount: Int64)]
        let button: CGMouseButton
        switch action {
        case .move:
            sequence = [(.mouseMoved, 0)]
            button = .left
        case .click:
            sequence = [(.leftMouseDown, 1), (.leftMouseUp, 1)]
            button = .left
        case .doubleClick:
            sequence = [(.leftMouseDown, 1), (.leftMouseUp, 1), (.leftMouseDown, 2), (.leftMouseUp, 2)]
            button = .left
        case .secondaryClick:
            sequence = [(.rightMouseDown, 1), (.rightMouseUp, 1)]
            button = .right
        case .middleClick, .backClick, .forwardClick:
            sequence = [(.otherMouseDown, 1), (.otherMouseUp, 1)]
            button = .center
        case .down:
            sequence = [(.leftMouseDown, 1)]
            button = .left
        case .drag:
            sequence = [(.leftMouseDragged, 1)]
            button = .left
        case .up:
            sequence = [(.leftMouseUp, 1)]
            button = .left
        case .rightDown:
            sequence = [(.rightMouseDown, 1)]
            button = .right
        case .rightDrag:
            sequence = [(.rightMouseDragged, 1)]
            button = .right
        case .rightUp:
            sequence = [(.rightMouseUp, 1)]
            button = .right
        }
        let events = sequence.compactMap { step -> CGEvent? in
            guard let event = CGEvent(mouseEventSource: source, mouseType: step.type,
                                      mouseCursorPosition: point, mouseButton: button) else { return nil }
            event.flags = flags
            if action == .backClick { event.setIntegerValueField(.mouseEventButtonNumber, value: 3) }
            if action == .forwardClick { event.setIntegerValueField(.mouseEventButtonNumber, value: 4) }
            event.setIntegerValueField(.mouseEventClickState, value: step.clickCount)
            return event
        }
        return events.count == sequence.count ? events : nil
    }

    private static func postText(_ text: String, focusedPID: pid_t?, source: CGEventSource) -> Rejection? {
        // Use short Unicode events and keep surrogate pairs intact.
        let units = Array(text.utf16)
        var offset = 0
        while offset < units.count {
            var end = min(offset + 20, units.count)
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            let chunk = Array(units[offset..<end])
            if let rejection = postKey(0, flags: [], focusedPID: focusedPID, source: source, text: chunk) {
                return rejection
            }
            offset = end
        }
        return nil
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags, focusedPID: pid_t?, source: CGEventSource,
                                text: [UniChar] = []) -> Rejection? {
        // A Unicode paste can span several event pairs. Stop if focus changes.
        guard GuestScreenSystemSession.isActive else { return .inactiveSession }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == focusedPID else { return .focusUnavailable }
        guard let down = keyboardEvent(code, down: true, flags: flags, source: source),
              let up = keyboardEvent(code, down: false, flags: flags, source: source) else { return .eventCreationFailed }
        for event in [down, up] {
            if !text.isEmpty {
                event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
            }
            event.post(tap: .cghidEventTap)
        }
        return nil
    }

    private static func postPhysicalKey(_ key: GuestInputFrame.Key, down: Bool, flags: [GuestInputFrame.Modifier],
                                        source: CGEventSource) -> Rejection? {
        guard let event = keyboardEvent(key.virtualCode, down: down, flags: modifierFlags(flags), source: source) else {
            return .eventCreationFailed
        }
        if key.modifier != nil { event.type = .flagsChanged }
        event.post(tap: .cghidEventTap)
        return nil
    }

    // A source remembers flags from its last posted event. Start from a source that never
    // posts so Quartz supplies only this key's intrinsic Fn and numeric-pad flags.
    private static let neutralKeyboardSource = CGEventSource(stateID: .privateState)

    static func keyboardEvent(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, source: CGEventSource) -> CGEvent? {
        guard let neutralKeyboardSource,
              let event = CGEvent(keyboardEventSource: neutralKeyboardSource, virtualKey: code, keyDown: down) else { return nil }
        let intrinsic = event.flags.intersection([.maskSecondaryFn, .maskNumericPad])
        event.setSource(source)
        event.flags = flags.union(intrinsic)
        return event
    }

    static func modifierEvent(_ modifier: GuestInputFrame.Modifier, down: Bool, flags: [GuestInputFrame.Modifier],
                              source: CGEventSource) -> CGEvent? {
        let code: Int
        switch modifier {
        case .command: code = kVK_Command
        case .shift: code = kVK_Shift
        case .option: code = kVK_Option
        case .control: code = kVK_Control
        }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down) else { return nil }
        event.type = .flagsChanged
        event.flags = modifierFlags(flags)
        return event
    }

    private static func postModifier(_ modifier: GuestInputFrame.Modifier, down: Bool, flags: [GuestInputFrame.Modifier],
                                     source: CGEventSource) -> Bool {
        guard let event = modifierEvent(modifier, down: down, flags: flags, source: source) else { return false }
        event.post(tap: .cghidEventTap)
        return true
    }

    private static func modifierFlags(_ modifiers: [GuestInputFrame.Modifier]) -> CGEventFlags {
        modifiers.reduce(into: []) { flags, modifier in
            switch modifier {
            case .shift: flags.insert(.maskShift)
            case .control: flags.insert(.maskControl)
            case .option: flags.insert(.maskAlternate)
            case .command: flags.insert(.maskCommand)
            }
        }
    }
}

private extension NSWindow {
    func isOnSharedDisplay(_ displayBounds: CGRect) -> Bool {
        guard isVisible, !isMiniaturized, let screen, screen.frame.contains(frame),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
        return CGDisplayBounds(id) == displayBounds
    }
}

extension UnifiedWorkspaceWindow {
    func focusedLocalTerminal(in displayBounds: CGRect) -> WKWebView? {
        let display: TerminalDisplay
        switch workspace.selectedTab {
        case let .local(session)? where session.state == .active: display = session.display
        case let .remote(tab)? where tab.peer.session.remoteTerminalInputAllowed:
            guard let stream = workspace.attachment(for: tab.peer), stream.state == .active else { return nil }
            display = stream.display
        default: return nil
        }
        guard attachedSheet == nil, sheetParent == nil, navigation.page == .terminal, isOnSharedDisplay(displayBounds),
              let web = display.desktopWebView, web.window === self, !web.isHiddenOrHasHiddenAncestor,
              let responder = firstResponder as? NSView,
              responder === web || responder.isDescendant(of: web) else { return nil }
        return web
    }
}

extension GuestScreenInput.Environment {
    init(isTrusted: @escaping () -> Bool, permitsInteraction: @escaping () -> Bool,
         bounds: @escaping (CGDirectDisplayID) -> CGRect?, focusedApplication: @escaping (CGRect) -> pid_t?,
         post: @escaping (GuestScreenInput.Event) -> Bool) {
        self.init(isTrusted: isTrusted, sessionIsActive: permitsInteraction,
                  bounds: bounds, keyboardDestination: {
                      focusedApplication($0).map { .sessionKeyboard(focusedPID: $0) }
                  },
                  post: { event, _ in post(event) ? nil : .eventCreationFailed })
    }
}

extension GuestInputFrame.Key {
    // The hardware viewer forwards modifier transitions separately from physical key strokes.
    private static let keysByVirtualCode = Dictionary(uniqueKeysWithValues: allCases.filter { $0.modifier == nil }.map { ($0.virtualCode, $0) })

    init?(virtualCode: CGKeyCode) {
        guard let key = Self.keysByVirtualCode[virtualCode] else { return nil }
        self = key
    }

    var virtualCode: CGKeyCode {
        switch self {
        case .returnKey: return CGKeyCode(kVK_Return)
        case .tab: return CGKeyCode(kVK_Tab)
        case .escape: return CGKeyCode(kVK_Escape)
        case .backspace: return CGKeyCode(kVK_Delete)
        case .delete: return CGKeyCode(kVK_ForwardDelete)
        case .space: return CGKeyCode(kVK_Space)
        case .leftArrow: return CGKeyCode(kVK_LeftArrow)
        case .rightArrow: return CGKeyCode(kVK_RightArrow)
        case .upArrow: return CGKeyCode(kVK_UpArrow)
        case .downArrow: return CGKeyCode(kVK_DownArrow)
        case .home: return CGKeyCode(kVK_Home)
        case .end: return CGKeyCode(kVK_End)
        case .pageUp: return CGKeyCode(kVK_PageUp)
        case .pageDown: return CGKeyCode(kVK_PageDown)
        case .insert: return CGKeyCode(kVK_Help)
        case .shiftLeft: return CGKeyCode(kVK_Shift)
        case .shiftRight: return CGKeyCode(kVK_RightShift)
        case .controlLeft: return CGKeyCode(kVK_Control)
        case .controlRight: return CGKeyCode(kVK_RightControl)
        case .altLeft: return CGKeyCode(kVK_Option)
        case .altRight: return CGKeyCode(kVK_RightOption)
        case .metaLeft: return CGKeyCode(kVK_Command)
        case .metaRight: return CGKeyCode(kVK_RightCommand)
        case .a: return CGKeyCode(kVK_ANSI_A)
        case .c: return CGKeyCode(kVK_ANSI_C)
        case .d: return CGKeyCode(kVK_ANSI_D)
        case .e: return CGKeyCode(kVK_ANSI_E)
        case .k: return CGKeyCode(kVK_ANSI_K)
        case .l: return CGKeyCode(kVK_ANSI_L)
        case .r: return CGKeyCode(kVK_ANSI_R)
        case .u: return CGKeyCode(kVK_ANSI_U)
        case .w: return CGKeyCode(kVK_ANSI_W)
        case .z: return CGKeyCode(kVK_ANSI_Z)
        case .b: return CGKeyCode(kVK_ANSI_B)
        case .f: return CGKeyCode(kVK_ANSI_F)
        case .g: return CGKeyCode(kVK_ANSI_G)
        case .h: return CGKeyCode(kVK_ANSI_H)
        case .i: return CGKeyCode(kVK_ANSI_I)
        case .j: return CGKeyCode(kVK_ANSI_J)
        case .m: return CGKeyCode(kVK_ANSI_M)
        case .n: return CGKeyCode(kVK_ANSI_N)
        case .o: return CGKeyCode(kVK_ANSI_O)
        case .p: return CGKeyCode(kVK_ANSI_P)
        case .q: return CGKeyCode(kVK_ANSI_Q)
        case .s: return CGKeyCode(kVK_ANSI_S)
        case .t: return CGKeyCode(kVK_ANSI_T)
        case .v: return CGKeyCode(kVK_ANSI_V)
        case .x: return CGKeyCode(kVK_ANSI_X)
        case .y: return CGKeyCode(kVK_ANSI_Y)
        case .zero: return CGKeyCode(kVK_ANSI_0)
        case .one: return CGKeyCode(kVK_ANSI_1)
        case .two: return CGKeyCode(kVK_ANSI_2)
        case .three: return CGKeyCode(kVK_ANSI_3)
        case .four: return CGKeyCode(kVK_ANSI_4)
        case .five: return CGKeyCode(kVK_ANSI_5)
        case .six: return CGKeyCode(kVK_ANSI_6)
        case .seven: return CGKeyCode(kVK_ANSI_7)
        case .eight: return CGKeyCode(kVK_ANSI_8)
        case .nine: return CGKeyCode(kVK_ANSI_9)
        case .minus: return CGKeyCode(kVK_ANSI_Minus)
        case .equal: return CGKeyCode(kVK_ANSI_Equal)
        case .leftBracket: return CGKeyCode(kVK_ANSI_LeftBracket)
        case .rightBracket: return CGKeyCode(kVK_ANSI_RightBracket)
        case .backslash: return CGKeyCode(kVK_ANSI_Backslash)
        case .semicolon: return CGKeyCode(kVK_ANSI_Semicolon)
        case .quote: return CGKeyCode(kVK_ANSI_Quote)
        case .comma: return CGKeyCode(kVK_ANSI_Comma)
        case .period: return CGKeyCode(kVK_ANSI_Period)
        case .slash: return CGKeyCode(kVK_ANSI_Slash)
        case .grave: return CGKeyCode(kVK_ANSI_Grave)
        case .isoSection: return CGKeyCode(kVK_ISO_Section)
        case .jisYen: return CGKeyCode(kVK_JIS_Yen)
        case .jisUnderscore: return CGKeyCode(kVK_JIS_Underscore)
        case .jisEisu: return CGKeyCode(kVK_JIS_Eisu)
        case .jisKana: return CGKeyCode(kVK_JIS_Kana)
        case .jisKeypadComma: return CGKeyCode(kVK_JIS_KeypadComma)
        case .keypadDecimal: return CGKeyCode(kVK_ANSI_KeypadDecimal)
        case .keypadMultiply: return CGKeyCode(kVK_ANSI_KeypadMultiply)
        case .keypadPlus: return CGKeyCode(kVK_ANSI_KeypadPlus)
        case .keypadClear: return CGKeyCode(kVK_ANSI_KeypadClear)
        case .keypadDivide: return CGKeyCode(kVK_ANSI_KeypadDivide)
        case .keypadEnter: return CGKeyCode(kVK_ANSI_KeypadEnter)
        case .keypadMinus: return CGKeyCode(kVK_ANSI_KeypadMinus)
        case .keypadEquals: return CGKeyCode(kVK_ANSI_KeypadEquals)
        case .keypad0: return CGKeyCode(kVK_ANSI_Keypad0)
        case .keypad1: return CGKeyCode(kVK_ANSI_Keypad1)
        case .keypad2: return CGKeyCode(kVK_ANSI_Keypad2)
        case .keypad3: return CGKeyCode(kVK_ANSI_Keypad3)
        case .keypad4: return CGKeyCode(kVK_ANSI_Keypad4)
        case .keypad5: return CGKeyCode(kVK_ANSI_Keypad5)
        case .keypad6: return CGKeyCode(kVK_ANSI_Keypad6)
        case .keypad7: return CGKeyCode(kVK_ANSI_Keypad7)
        case .keypad8: return CGKeyCode(kVK_ANSI_Keypad8)
        case .keypad9: return CGKeyCode(kVK_ANSI_Keypad9)
        case .f1: return CGKeyCode(kVK_F1)
        case .f2: return CGKeyCode(kVK_F2)
        case .f3: return CGKeyCode(kVK_F3)
        case .f4: return CGKeyCode(kVK_F4)
        case .f5: return CGKeyCode(kVK_F5)
        case .f6: return CGKeyCode(kVK_F6)
        case .f7: return CGKeyCode(kVK_F7)
        case .f8: return CGKeyCode(kVK_F8)
        case .f9: return CGKeyCode(kVK_F9)
        case .f10: return CGKeyCode(kVK_F10)
        case .f11: return CGKeyCode(kVK_F11)
        case .f12: return CGKeyCode(kVK_F12)
        case .f13: return CGKeyCode(kVK_F13)
        case .f14: return CGKeyCode(kVK_F14)
        case .f15: return CGKeyCode(kVK_F15)
        case .f16: return CGKeyCode(kVK_F16)
        case .f17: return CGKeyCode(kVK_F17)
        case .f18: return CGKeyCode(kVK_F18)
        case .f19: return CGKeyCode(kVK_F19)
        case .f20: return CGKeyCode(kVK_F20)
        }
    }
}
