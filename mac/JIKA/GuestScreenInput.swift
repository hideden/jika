import AppKit
import ApplicationServices
import Carbon.HIToolbox
import WebKit

@MainActor
final class GuestScreenInput {
    enum PointerAction {
        case move, click, doubleClick, secondaryClick, down, drag, up
    }

    enum Event {
        case pointer(PointerAction, CGPoint, modifiers: [GuestInputFrame.Modifier])
        case scroll(CGPoint, horizontal: Int32, vertical: Int32, modifiers: [GuestInputFrame.Modifier])
        case text(String, pid_t)
        case key(GuestInputFrame.Key, [GuestInputFrame.Modifier], pid_t)
        case modifier(GuestInputFrame.Modifier, down: Bool, flags: [GuestInputFrame.Modifier])
    }

    enum Rejection: String {
        case missingGrant = "grant-missing"
        case accessibilityDenied = "accessibility-denied"
        case inactiveSession = "session-inactive"
        case secureInput = "secure-input"
        case frontmostUnavailable = "frontmost-unavailable"
        case protectedFrontmost = "frontmost-protected"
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

    enum ForegroundPolicy: Equatable {
        case application, session
        case unavailable(Rejection)
    }

    enum Destination: Equatable {
        case desktop
        case application(pid_t)
        // The PID identifies the observed focus. Quartz delivers these events to the session.
        case sessionKeyboard(focusedPID: pid_t)
        case localTerminal(WKWebView)
        case localWindow(NSWindow)
        case verifiedApplication(pid_t)

        var keyboardPID: pid_t? {
            switch self {
            case .application(let pid), .sessionKeyboard(let pid): return pid
            case .localTerminal, .localWindow: return ProcessInfo.processInfo.processIdentifier
            default: return nil
            }
        }
    }

    struct Environment {
        let isTrusted: () -> Bool
        let sessionIsActive: () -> Bool
        let interactionRejection: () -> Rejection?
        let bounds: (CGDirectDisplayID) -> CGRect?
        let keyboardDestination: (CGRect) -> Destination?
        let secureInputEnabled: () -> Bool
        let verifiedApplication: (CGRect, CGPoint?) -> pid_t?
        let post: (Event, Destination) -> Rejection?
        var blocksLocalControl: () -> Bool = { false }
        var pointerTargetsLocalApplication: (CGPoint) -> Bool = { _ in false }
        var cursorLocation: () -> CGPoint? = { CGEvent(source: nil)?.location }
        var moveCursor: (CGPoint) -> Bool = { _ in false }
        var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var waitForDragStep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    }

    private struct Drag {
        var position: CGPoint
        let destination: Destination
        let modifiers: [GuestInputFrame.Modifier]
        let startedInLocalApplication: Bool
        var lastMoveTime: TimeInterval?
    }

    private let environment: Environment
    private var display: GuestScreenDisplay?
    private var drag: Drag?
    private var dragCompletion: Task<Void, Never>?
    private var lastHandlingResult: HandlingResult?
    private var lastSubmissionWasScoped: Bool?
    // All screen shares control the same mouse buttons and hardware modifiers.
    private static weak var heldInputOwner: GuestScreenInput?
    private var heldModifiers = Set<GuestInputFrame.Modifier>()

    var hasGrant: Bool { display != nil }
    var hasHeldModifiers: Bool { !heldModifiers.isEmpty }
    private var anotherPeerHoldsInput: Bool {
        Self.heldInputOwner.map { $0 !== self } ?? false
    }

    var grantStillValid: Bool {
        guard let display else { return false }
        return grantRejection(for: display) == nil
    }

    var canResumeInteraction: Bool {
        guard let display, grantStillValid, !anotherPeerHoldsInput,
              environment.interactionRejection() == nil else { return false }
        return !environment.secureInputEnabled() || environment.keyboardDestination(display.bounds) != nil ||
            environment.verifiedApplication(display.bounds, nil) != nil
    }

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
            interactionRejection: Self.interactionRejection,
            bounds: GuestScreenDisplay.activeBounds(for:),
            keyboardDestination: {
                Self.keyboardDestination(in: $0, application: NSWorkspace.shared.frontmostApplication,
                                         keyWindow: NSApp.keyWindow, modalWindow: NSApp.modalWindow)
            },
            secureInputEnabled: IsSecureEventInputEnabled,
            verifiedApplication: Self.verifiedApplication(in:at:),
            post: { Self.post($0, to: $1, source: source) },
            blocksLocalControl: { UserDefaults.standard.bool(forKey: MacScreenSharingPreferences.blockScreenControlOfJIKAKey) },
            pointerTargetsLocalApplication: Self.pointerTargetsLocalApplication(at:),
            moveCursor: { CGWarpMouseCursorPosition($0) == .success }
        ))
    }

    init(environment: Environment) {
        self.environment = environment
    }

    func initialGrantRejection(for display: GuestScreenDisplay) -> Rejection? {
        grantRejection(for: display) ?? environment.interactionRejection()
    }

    func grant(on display: GuestScreenDisplay) -> Bool {
        revoke()
        if let reason = initialGrantRejection(for: display) {
            GuestDiagnostics.record("host.control.grant-rejected.\(reason.rawValue)")
            return false
        }
        self.display = display
        lastHandlingResult = nil
        lastSubmissionWasScoped = nil
        return true
    }

    func releasePointer() {
        cancelDragCompletion()
        guard let drag else { return }
        self.drag = nil
        releaseOwnershipIfIdle()
        guard let display, grantRejection(for: display) == nil, environment.interactionRejection() == nil,
              pointerDestination(in: display.bounds, at: drag.position) == drag.destination else { return }
        _ = environment.post(.pointer(.up, drag.position, modifiers: flags(with: drag.modifiers)), drag.destination)
    }

    func releaseAllInput() {
        releasePointer()
        releaseModifiers(except: [])
    }

    func revoke() {
        releaseAllInput()
        display = nil
    }

    static func releaseHeldInput() { heldInputOwner?.releaseAllInput() }

    private func releaseOwnershipIfIdle() {
        if heldModifiers.isEmpty, drag == nil, Self.heldInputOwner === self { Self.heldInputOwner = nil }
    }

    private func flags(with extra: [GuestInputFrame.Modifier]) -> [GuestInputFrame.Modifier] {
        GuestInputFrame.Modifier.allCases.filter { heldModifiers.contains($0) || extra.contains($0) }
    }

    private func releaseModifiers(except keep: Set<GuestInputFrame.Modifier>) {
        for modifier in GuestInputFrame.Modifier.allCases.reversed()
        where heldModifiers.contains(modifier) && !keep.contains(modifier) {
            heldModifiers.remove(modifier)
            _ = environment.post(.modifier(modifier, down: false, flags: flags(with: [])), .desktop)
        }
        releaseOwnershipIfIdle()
    }

    private func applyHeldModifiers(_ desired: Set<GuestInputFrame.Modifier>) -> Rejection? {
        releaseModifiers(except: desired)
        for modifier in GuestInputFrame.Modifier.allCases where desired.contains(modifier) && !heldModifiers.contains(modifier) {
            if let reason = environment.post(.modifier(modifier, down: true, flags: flags(with: [modifier])), .desktop) {
                return reason
            }
            heldModifiers.insert(modifier)
            Self.heldInputOwner = self
        }
        return nil
    }

    func moveCursorForUnavailableTap(_ frame: GuestInputFrame) -> Bool {
        guard case .click(let x, let y) = frame, let display, drag == nil, grantStillValid, !anotherPeerHoldsInput,
              environment.secureInputEnabled() || environment.interactionRejection() == .protectedFrontmost,
              let point = display.point(x: x, y: y) else { return false }
        return environment.moveCursor(point)
    }

    @discardableResult
    func handle(_ frame: GuestInputFrame) -> HandlingResult {
        guard let display else { return .revoked(.missingGrant) }
        guard frame.isValid else { return reject(.invalidFrame) }
        if case .heldModifiers(let requested) = frame, Set(requested).isSubset(of: heldModifiers) {
            releaseModifiers(except: Set(requested))
            return .applied
        }
        if let reason = grantRejection(for: display) ?? environment.interactionRejection() {
            return reject(reason)
        }
        if anotherPeerHoldsInput { return reject(.inputInUse) }

        switch frame {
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
            guard let destination = pointerDestination(in: display.bounds, at: point) else { return reject(.secureInput) }
            let action: PointerAction
            switch frame {
            case .movePointer: action = .move
            case .doubleClick, .modifiedPointer(.doubleClick, _, _, _): action = .doubleClick
            case .secondaryClick, .modifiedPointer(.secondaryClick, _, _, _): action = .secondaryClick
            default: action = .click
            }
            var modifiers = flags(with: [])
            if case .modifiedPointer(_, _, _, let momentary) = frame { modifiers = flags(with: momentary) }
            return dispatch(.pointer(action, point, modifiers: modifiers), to: destination)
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
            guard let destination = pointerDestination(in: display.bounds, at: point) else { return reject(.secureInput) }
            return dispatch(.scroll(point, horizontal: horizontal, vertical: vertical, modifiers: flags(with: [])), to: destination)
        case .text(let text):
            guard drag == nil else { return reject(.invalidGestureState) }
            guard let destination = environment.keyboardDestination(display.bounds),
                  let pid = destination.keyboardPID else { return reject(.focusUnavailable) }
            if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
            return dispatch(.text(text, pid), to: destination)
        case .key(let key, let modifiers):
            guard drag == nil else { return reject(.invalidGestureState) }
            guard let destination = environment.keyboardDestination(display.bounds),
                  let application = destination.keyboardPID else { return reject(.focusUnavailable) }
            let effective = flags(with: modifiers)
            if Self.isSystemShortcut(key, modifiers: effective) {
                let previous = heldModifiers
                if let reason = applyHeldModifiers(Set(effective)) { return reject(reason) }
                defer { releaseModifiers(except: previous) }
                let shortcutTarget: Destination = destination == .sessionKeyboard(focusedPID: application) ? destination : .desktop
                return dispatch(.key(key, effective, application), to: shortcutTarget)
            }
            if blocksKeyboard(to: destination) { return reject(.jikaControlBlocked) }
            return dispatch(.key(key, effective, application), to: destination)
        }
    }

    private func handleDrag(_ action: PointerAction, x: Double, y: Double, display: GuestScreenDisplay,
                            modifiers: [GuestInputFrame.Modifier] = []) -> HandlingResult {
        if action != .down && drag == nil { return .applied }
        if action == .down && drag != nil { return reject(.invalidGestureState) }
        guard let point = display.point(x: x, y: y) else { return reject(.displayGeometry) }
        guard let destination = pointerDestination(in: display.bounds, at: point),
              drag.map({ $0.destination == destination }) != false else { return reject(.secureInput) }
        if action == .drag, blocksPointer(at: point, destination: destination) { return reject(.jikaControlBlocked) }

        let wasInterpolating = dragCompletion != nil
        let currentFlags = flags(with: drag?.modifiers ?? modifiers)
        cancelDragCompletion()
        if action == .drag, let drag {
            let now = environment.uptime()
            let gap = drag.lastMoveTime.map { now - $0 } ?? 0
            // Spread a late reported move over a few refreshes. Never extrapolate
            // past the received position or interpolate across a longer pause.
            let steps: Int
            if destination != .desktop || hypot(point.x - drag.position.x, point.y - drag.position.y) < 4 {
                steps = 1
            } else {
                switch gap {
                case 0.024..<0.050: steps = 2
                case 0.050...0.180: steps = 3
                default: steps = 1
                }
            }
            let position = Self.dragPosition(from: drag.position, to: point, step: 1, of: steps)
            let result = dispatch(.pointer(.drag, position, modifiers: currentFlags), to: destination)
            guard result == .applied else { return result }
            self.drag?.position = position
            self.drag?.lastMoveTime = now
            if steps > 1 { scheduleDragCompletion(from: drag.position, to: point, steps: steps, startTime: now) }
            return .applied
        }

        if action == .up, wasInterpolating, drag?.position != point {
            let result = dispatch(.pointer(.drag, point, modifiers: currentFlags), to: destination)
            guard result == .applied else { return result }
        }
        let result = dispatch(.pointer(action, point, modifiers: currentFlags), to: destination)
        if result == .applied {
            drag = action == .up ? nil : Drag(position: point, destination: destination, modifiers: modifiers,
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
        guard let display, drag?.destination == .desktop else { return false }
        guard !anotherPeerHoldsInput else { _ = reject(.inputInUse); return false }
        if let reason = grantRejection(for: display) ?? environment.interactionRejection() {
            _ = reject(reason)
            return false
        }
        guard !environment.secureInputEnabled() else { _ = reject(.secureInput); return false }
        guard dispatch(.pointer(.drag, point, modifiers: flags(with: drag?.modifiers ?? [])), to: .desktop) == .applied else { return false }
        drag?.position = point
        return true
    }

    private func cancelDragCompletion() {
        dragCompletion?.cancel()
        dragCompletion = nil
    }

    private func pointerDestination(in bounds: CGRect, at point: CGPoint) -> Destination? {
        guard environment.secureInputEnabled() else { return .desktop }
        return environment.verifiedApplication(bounds, point).map(Destination.verifiedApplication)
    }

    private func blocksKeyboard(to destination: Destination) -> Bool {
        environment.blocksLocalControl() && destination.keyboardPID == ProcessInfo.processInfo.processIdentifier
    }

    private func blocksPointer(at point: CGPoint, destination: Destination) -> Bool {
        environment.blocksLocalControl() && (drag?.startedInLocalApplication == true ||
            destination == .verifiedApplication(ProcessInfo.processInfo.processIdentifier) ||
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
            if blocksPointer(at: point, destination: destination) { return reject(.jikaControlBlocked) }
        default: break
        }
        if let reason = environment.post(event, destination) { return reject(reason) }
        let scoped: Bool
        if case .verifiedApplication = destination { scoped = true } else { scoped = false }
        if lastHandlingResult != .applied || lastSubmissionWasScoped != scoped {
            GuestDiagnostics.record(scoped ? "host.input.submitted.verified-application" : "host.input.submitted")
        }
        lastSubmissionWasScoped = scoped
        lastHandlingResult = .applied
        return .applied
    }

    private func reject(_ reason: Rejection) -> HandlingResult {
        releaseAllInput()
        let result: HandlingResult
        switch reason {
        case .missingGrant, .accessibilityDenied, .inactiveSession, .displayGeometry, .eventSourceUnavailable:
            display = nil
            result = .revoked(reason)
        default:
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

    static func keyboardDestination(in bounds: CGRect, application: NSRunningApplication?,
                                    keyWindow: NSWindow?, modalWindow: NSWindow?) -> Destination? {
        guard let application, !application.isTerminated else { return nil }
        let pid = application.processIdentifier
        if pid == ProcessInfo.processInfo.processIdentifier {
            guard var window = modalWindow ?? keyWindow else { return nil }
            while let sheet = window.attachedSheet { window = sheet }
            guard window.isOnSharedDisplay(bounds) else { return nil }
            if let workspace = window as? UnifiedWorkspaceWindow, let web = workspace.focusedLocalTerminal(in: bounds) {
                return .localTerminal(web)
            }
            return .localWindow(window)
        }
        let policy = foregroundPolicy(for: application)
        if case .unavailable = policy { return nil }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.15)
        guard let window = accessibilityElement(kAXFocusedWindowAttribute, from: element),
              let frame = windowFrame(window), bounds.contains(frame),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        if policy == .session {
            guard let focus = accessibilityElement(kAXFocusedUIElementAttribute, from: element),
                  elementPID(focus) == pid else { return nil }
            if let subrole = attribute(kAXSubroleAttribute, from: focus) as? String,
               dialogSubroles.contains(subrole) { return nil }
            if !CFEqual(focus, window) {
                guard let top = accessibilityElement(kAXTopLevelUIElementAttribute, from: focus),
                      CFEqual(top, window) else { return nil }
            }
            return .sessionKeyboard(focusedPID: pid)
        }
        return .application(pid)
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

    private static func verifiedApplication(in bounds: CGRect, at point: CGPoint?) -> pid_t? {
        guard let application = ordinaryFrontmostApplication() else { return nil }
        let pid = application.processIdentifier
        // The system AX hit test observes window z-order, including windows from other applications.
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        guard let focused = accessibilityElement(kAXFocusedApplicationAttribute, from: system),
              elementPID(focused) == pid,
              let window = accessibilityElement(kAXFocusedWindowAttribute, from: focused), elementPID(window) == pid,
              attribute(kAXRoleAttribute, from: window) as? String == kAXWindowRole,
              attribute(kAXSubroleAttribute, from: window) as? String == kAXStandardWindowSubrole,
              attribute(kAXModalAttribute, from: window) as? Bool == false,
              let frame = windowFrame(window), bounds.contains(frame),
              let focus = accessibilityElement(kAXFocusedUIElementAttribute, from: system) else { return nil }
        let secure = IsSecureEventInputEnabled()
        guard isOrdinaryElement(focus, in: window, pid: pid, secure: secure) else { return nil }
        let hitPoint = point ?? CGPoint(x: frame.midX, y: frame.midY)
        guard frame.contains(hitPoint) else { return nil }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(hitPoint.x), Float(hitPoint.y), &hit) == .success,
              let hit, isOrdinaryElement(hit, in: window, pid: pid, secure: secure),
              ordinaryFrontmostApplication()?.processIdentifier == pid else { return nil }
        return pid
    }

    private static func isOrdinaryElement(_ element: AXUIElement, in window: AXUIElement, pid: pid_t, secure: Bool) -> Bool {
        guard elementPID(element) == pid else { return false }
        if CFEqual(element, window) { return true }
        guard let role = attribute(kAXRoleAttribute, from: element) as? String, ordinaryRoles.contains(role),
              !secure || role != kAXTextFieldRole else { return false }
        if let subrole = attribute(kAXSubroleAttribute, from: element) as? String,
           subrole == kAXSecureTextFieldSubrole || dialogSubroles.contains(subrole) {
            return false
        }
        guard let top = accessibilityElement(kAXTopLevelUIElementAttribute, from: element) else { return false }
        return CFEqual(top, window)
    }

    private static let ordinaryRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole,
        kAXImageRole, kAXGroupRole, kAXScrollAreaRole, kAXSliderRole, kAXTableRole, kAXOutlineRole, kAXRowRole,
        kAXCellRole, kAXSplitGroupRole, kAXTabGroupRole, kAXToolbarRole
    ]

    private static let dialogSubroles: Set<String> = [
        kAXDialogSubrole, kAXSystemDialogSubrole,
        kAXApplicationDialogSubrole, kAXApplicationAlertDialogSubrole
    ]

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

    private static func interactionRejection() -> Rejection? {
        if case .unavailable(let reason) = foregroundPolicy(for: NSWorkspace.shared.frontmostApplication) { return reason }
        return nil
    }

    private static func foregroundPolicy(for application: NSRunningApplication?) -> ForegroundPolicy {
        guard let application, !application.isTerminated else { return .unavailable(.frontmostUnavailable) }
        return foregroundPolicy(identifier: application.bundleIdentifier, activation: application.activationPolicy,
                                bundleURL: application.bundleURL)
    }

    static func foregroundPolicy(identifier: String?, activation: NSApplication.ActivationPolicy,
                                 bundleURL: @autoclosure () -> URL?) -> ForegroundPolicy {
        guard let identifier else { return .unavailable(.frontmostUnavailable) }
        if identifier == "com.apple.loginwindow" {
            return bundleURL()?.standardizedFileURL.path == "/System/Library/CoreServices/loginwindow.app"
                ? .session : .unavailable(.protectedFrontmost)
        }
        if blockedApplications.contains(identifier) { return .unavailable(.protectedFrontmost) }
        return activation == .regular ? .application : .unavailable(.frontmostUnavailable)
    }

    private static func ordinaryFrontmostApplication() -> NSRunningApplication? {
        guard let application = NSWorkspace.shared.frontmostApplication,
              foregroundPolicy(for: application) == .application else { return nil }
        return application
    }

    private static let blockedApplications: Set<String> = [
        "com.apple.systempreferences", "com.apple.SecurityAgent",
        "com.apple.dock", "com.apple.controlcenter", "com.apple.systemuiserver"
    ]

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
        // A held key must also be released if the switcher or a protected window
        // has taken focus. This branch can only release our own recorded downs.
        if case .modifier(let modifier, false, let remaining) = event {
            return postModifier(modifier, down: false, flags: remaining, source: source) ? nil : .eventCreationFailed
        }
        guard GuestScreenSystemSession.isActive else { return .inactiveSession }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let policy = foregroundPolicy(for: frontmost)
        if case .unavailable(let reason) = policy { return reason }
        // Use the system event queue while Secure Event Input is active so macOS
        // decides delivery. Never use direct app or responder dispatch in that mode.
        let usesSessionKeyboard = IsSecureEventInputEnabled()
        let target: pid_t?
        switch destination {
        case .localWindow(let window):
            guard policy == .application, frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return .focusUnavailable }
            if !usesSessionKeyboard { return send(event, toLocalWindow: window, source: source) }
            target = nil
        case .localTerminal(let web):
            guard policy == .application, frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return .focusUnavailable }
            if !usesSessionKeyboard { return send(event, toFocusedTerminal: web, source: source) }
            target = nil
        case .desktop:
            target = nil
        case .sessionKeyboard(let pid):
            guard policy == .session, frontmost?.processIdentifier == pid else { return .focusUnavailable }
            target = nil
        case .application(let pid):
            guard policy == .application, frontmost?.processIdentifier == pid else { return .focusUnavailable }
            target = pid
        case .verifiedApplication(let pid):
            guard ordinaryFrontmostApplication()?.processIdentifier == pid else { return .focusUnavailable }
            target = pid
        }
        switch event {
        case .pointer(let action, let point, let modifiers):
            guard let events = pointerEvents(for: action, at: point, source: source, flags: modifierFlags(modifiers)) else {
                return .eventCreationFailed
            }
            for event in events {
                guard submitPointer(event, to: target) else { return .secureInput }
            }
        case .scroll(let point, let horizontal, let vertical, let modifiers):
            guard let scroll = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                       wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return .eventCreationFailed }
            scroll.location = point
            scroll.flags = modifierFlags(modifiers)
            guard submitPointer(scroll, to: target) else { return .secureInput }
        case .text(let text, let pid):
            guard destination.keyboardPID == pid else { return .focusUnavailable }
            return postText(text, to: target, focusedPID: pid, source: source) ? nil : .eventCreationFailed
        case .key(let key, let modifiers, let pid):
            let systemShortcut = destination == .desktop && isSystemShortcut(key, modifiers: modifiers)
                && ordinaryFrontmostApplication()?.processIdentifier == pid
            guard destination.keyboardPID == pid || systemShortcut else { return .focusUnavailable }
            return postKey(key.virtualCode, flags: modifierFlags(modifiers), to: target, focusedPID: pid,
                           source: source) ? nil : .eventCreationFailed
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
            guard let cg = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return .eventCreationFailed }
            cg.flags = flags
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

    private static func submitPointer(_ event: CGEvent, to application: pid_t?) -> Bool {
        guard application != nil || !IsSecureEventInputEnabled() else { return false }
        submit(event, to: application)
        return true
    }

    private static func submit(_ event: CGEvent, to application: pid_t?) {
        if let application {
            event.postToPid(application)
        } else {
            event.post(tap: .cghidEventTap)
        }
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
        case .down:
            sequence = [(.leftMouseDown, 1)]
            button = .left
        case .drag:
            sequence = [(.leftMouseDragged, 1)]
            button = .left
        case .up:
            sequence = [(.leftMouseUp, 1)]
            button = .left
        }
        let events = sequence.compactMap { step -> CGEvent? in
            guard let event = CGEvent(mouseEventSource: source, mouseType: step.type,
                                      mouseCursorPosition: point, mouseButton: button) else { return nil }
            event.flags = flags
            event.setIntegerValueField(.mouseEventClickState, value: step.clickCount)
            return event
        }
        return events.count == sequence.count ? events : nil
    }

    private static func postText(_ text: String, to pid: pid_t?, focusedPID: pid_t, source: CGEventSource) -> Bool {
        // Use short Unicode events and keep surrogate pairs intact.
        let units = Array(text.utf16)
        var offset = 0
        while offset < units.count {
            var end = min(offset + 20, units.count)
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            let chunk = Array(units[offset..<end])
            guard postKey(0, flags: [], to: pid, focusedPID: focusedPID, source: source, text: chunk) else { return false }
            offset = end
        }
        return true
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags, to pid: pid_t?, focusedPID: pid_t, source: CGEventSource,
                                text: [UniChar] = []) -> Bool {
        let target = IsSecureEventInputEnabled() ? nil : pid
        // A Unicode paste can span several event pairs. Check the session focus
        // for each pair and keep the down and up events on the same route.
        if target == nil, !GuestScreenSystemSession.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != focusedPID {
            return false
        }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            if !text.isEmpty {
                event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
            }
            submit(event, to: target)
        }
        return true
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
        case let .remote(_, session, _)? where session.terminalState == .active && session.remoteTerminalInputAllowed:
            display = session.terminalDisplay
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
        self.init(isTrusted: isTrusted, sessionIsActive: permitsInteraction, interactionRejection: { nil },
                  bounds: bounds, keyboardDestination: { focusedApplication($0).map(GuestScreenInput.Destination.application) },
                  secureInputEnabled: { false },
                  verifiedApplication: { bounds, _ in focusedApplication(bounds) },
                  post: { event, _ in post(event) ? nil : .eventCreationFailed })
    }
}

private extension GuestInputFrame.Key {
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
        }
    }
}
