import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
struct MacRemoteControlSurface: NSViewRepresentable {
    let image: CGImage
    let inputGrant: UUID?
    var sendShortcuts = false
    var swipeMode: ScreenSwipeMode?
    var captureChanged: (MacScreenCaptureStatus) -> Void = { _ in }
    let send: (GuestInputFrame) -> Void

    func makeNSView(context: Context) -> PointerView { PointerView() }
    func updateNSView(_ view: PointerView, context: Context) {
        view.inputGrant = inputGrant
        view.send = send
        view.captureChanged = captureChanged
        view.swipeMode = swipeMode
        view.display(image)
        view.sendShortcuts = sendShortcuts
    }
    static func dismantleNSView(_ view: PointerView, coordinator: ()) {
        view.detach()
    }

    private final class PrimaryClick: NSClickGestureRecognizer {
        private(set) var clickCount = 0

        override func mouseDown(with event: NSEvent) {
            clickCount = event.clickCount
            super.mouseDown(with: event)
        }
    }

    final class PointerView: NSView, NSGestureRecognizerDelegate {
        var send: (GuestInputFrame) -> Void = { _ in }
        var captureChanged: (MacScreenCaptureStatus) -> Void = { _ in }
        var sendShortcuts = false {
            didSet {
                if oldValue != sendShortcuts { refreshCapture() }
            }
        }
        private let shortcutTap = MacScreenShortcutTap()
        private weak var previousResponder: NSResponder?
        private var captureRequested = false
        private var captureStatus = MacScreenCaptureStatus.idle
        private var remoteModifiers = [GuestInputFrame.Modifier]()
        private var trackingMenu = false
        private var capturesInput: Bool { captureStatus != .idle && eligibleWindow && window?.firstResponder === self }
        private var eligibleWindow: Bool {
            controlEnabled && window?.isKeyWindow == true && window?.attachedSheet == nil &&
                !isHiddenOrHasHiddenAncestor && !trackingMenu
        }
        var inputGrant: UUID? {
            didSet {
                guard oldValue != inputGrant else { return }
                cancelSwipe()
                stopCapture()
                updateTouchDelivery()
                captureRequested = false
                toolTip = controlEnabled ? L("screen.keyboard.click.to.type") : nil
                finishInteraction()
                // A mouse press can span a grant change. Start the new grant with fresh recognizers.
                for recognizer in [click, secondary, drag] as [NSGestureRecognizer] {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = controlEnabled
                }
                if window?.firstResponder === self { window?.makeFirstResponder(nil) }
                updateKeyMonitor()
                refreshCapture()
            }
        }
        private var controlEnabled: Bool { inputGrant != nil }
        private let videoLayer = CALayer()
        private var imageSize = CGSize.zero
        private var viewport = ScreenViewport(imageSize: .zero, bounds: .zero)
        private var pinchAnchor: CGPoint?
        private var pinchStartZoom: CGFloat = 1
        private var remotePinchScale: CGFloat?
        private var swipe = MacScreenTrackpadSwipe()
        private var auxiliaryButtons = Set<Int>()
        private var directSwipe = MacDirectTrackpadSwipe()
        private var directUpdates = ScreenTrackpadUpdates()
        private var trackingSwipe = false
        var swipeMode: ScreenSwipeMode? {
            didSet {
                guard oldValue != swipeMode else { return }
                cancelSwipe()
                updateTouchDelivery()
            }
        }
        private var updates = GuestGestureUpdates()
        private var timer: Task<Void, Never>?
        private let click = PrimaryClick()
        private var pendingClick: CGPoint?
        private var clickTimer: Task<Void, Never>?
        private let secondary = NSClickGestureRecognizer()
        private let drag = NSPanGestureRecognizer()
        private var cursorTracking: NSTrackingArea?
        private var keyMonitor: Any?

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { controlEnabled }

        override init(frame: NSRect) {
            super.init(frame: frame)
            let container = CALayer()
            container.isGeometryFlipped = true
            container.masksToBounds = true
            container.addSublayer(videoLayer)
            layer = container
            wantsLayer = true
            videoLayer.contentsGravity = .resize
            videoLayer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]

            secondary.buttonMask = 2
            for recognizer in [click, secondary, drag] as [NSGestureRecognizer] {
                recognizer.target = self
                recognizer.action = recognizer === drag ? #selector(dragged) : #selector(clicked)
                recognizer.delegate = self
                addGestureRecognizer(recognizer)
            }
            let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(magnified))
            addGestureRecognizer(pinch)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                               shouldRequireFailureOf other: NSGestureRecognizer) -> Bool {
            gestureRecognizer === click && other === drag
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification] {
                center.addObserver(self, selector: #selector(refreshCapture), name: name, object: window)
            }
            for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification] {
                center.addObserver(self, selector: #selector(suspendCapture), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
            center.addObserver(self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)
            updateKeyMonitor()
            refreshCapture()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window != nil { detach() }
            super.viewWillMove(toWindow: newWindow)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            suspendCapture()
            removeKeyMonitor()
            finishInteraction()
        }

        @objc private func menuOpened() {
            trackingMenu = true
            suspendCapture()
        }

        @objc private func menuClosed() {
            trackingMenu = false
            refreshCapture()
        }

        @objc private func suspendCapture() {
            captureRequested = false
            cancelSwipe()
            stopCapture()
            restoreFocus()
        }

        @objc private func refreshCapture() {
            guard let window else { suspendCapture(); return }
            updateCapture(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        func updateCapture(at location: CGPoint) {
            let overVideo = eligibleWindow && isOverImage(location)
            if trackingSwipe && !overVideo { cancelSwipe() }
            let requested = sendShortcuts && overVideo
            guard requested != captureRequested else { return }
            captureRequested = requested
            guard requested, let window else {
                stopCapture()
                restoreFocus()
                return
            }
            if window.firstResponder === self { startCapture() }
            else {
                previousResponder = window.firstResponder
                window.makeFirstResponder(self)
            }
        }

        private func restoreFocus() {
            defer { previousResponder = nil }
            if window?.firstResponder === self, let previousResponder { window?.makeFirstResponder(previousResponder) }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            if captureRequested { startCapture() }
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            stopCapture()
            return true
        }

        private func startCapture() {
            guard captureStatus == .idle, eligibleWindow else { return }
            shortcutTap.forward = { [weak self] type, event in
                guard let self, NSApp.isActive, self.capturesInput, self.window === NSApp.keyWindow,
                      self.pointerOverImage else { return false }
                return self.forwardShortcut(type, event)
            }
            shortcutTap.interrupted = { [weak self] in self?.releaseModifiers() }
            reportCapture(shortcutTap.start() ? .active : .appEventsOnly)
        }

        func forwardShortcut(_ type: CGEventType, _ event: CGEvent) -> Bool {
            guard capturesInput else { return false }
            let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            if type == .flagsChanged {
                syncModifiers(flags)
                return false // Keep AppKit's modifier state in sync as well.
            }
            // Text stays in the normal window event path. Intercept shortcuts before the Dock or menu bar.
            guard type == .keyDown, !flags.intersection([.command, .control, .option, .function]).isEmpty,
                  let key = GuestInputFrame.Key(virtualCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))
            else { return false }
            return sendCapturedKey(key, flags: flags)
        }

        private var pointerOverImage: Bool {
            guard let window else { return false }
            return isOverImage(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }

        private func isOverImage(_ location: CGPoint) -> Bool {
            visibleRect.contains(location) && point(location) != nil
        }

        private func stopCapture() {
            shortcutTap.stop()
            if captureStatus != .idle {
                flushPendingClick()
                finishInteraction()
            }
            auxiliaryButtons.removeAll()
            remotePinchScale = nil
            releaseModifiers()
            reportCapture(.idle)
        }

        private func reportCapture(_ status: MacScreenCaptureStatus) {
            guard captureStatus != status else { return }
            captureStatus = status
            // Layout and SwiftUI updates can change the capture area.
            let changed = captureChanged
            Task { @MainActor in changed(status) }
        }

        private func sendOrdinaryInput(_ frame: GuestInputFrame) {
            if directUpdates.hasActiveContacts { cancelSwipe() }
            send(frame)
        }

        private func releaseModifiers() {
            guard !remoteModifiers.isEmpty else { return }
            remoteModifiers = []
            sendOrdinaryInput(.heldModifiers([]))
        }

        private func syncModifiers(_ flags: NSEvent.ModifierFlags) {
            let modifiers = MacScreenShortcut.modifierKeys.filter { flags.contains($0.flag) }.map(\.modifier)
            guard remoteModifiers != modifiers else { return }
            flushPendingClick()
            remoteModifiers = modifiers
            sendOrdinaryInput(.heldModifiers(modifiers))
        }

        private func sendCapturedKey(_ key: GuestInputFrame.Key, flags: NSEvent.ModifierFlags, character: Character? = nil) -> Bool {
            flushPendingClick()
            var keyFlags = flags
            if flags.contains(.capsLock), flags.intersection([.command, .option, .control]).isEmpty,
               key.rawValue.count == 1, key.rawValue.first?.isLetter == true, let character {
                if character.isUppercase { keyFlags.insert(.shift) }
                else if character.isLowercase { keyFlags.remove(.shift) }
            }
            syncModifiers(keyFlags)
            sendOrdinaryInput(.key(key, modifiers: remoteModifiers))
            if keyFlags != flags { syncModifiers(flags) }
            return true
        }

        private func updateKeyMonitor() {
            guard controlEnabled, window != nil else {
                removeKeyMonitor()
                return
            }
            guard keyMonitor == nil else { return }
            // Intercept before window/tab commands and AppKit's input-source switching.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, event.window === window else { return false }
                    if self.sendShortcuts { self.refreshCapture() }
                    if event.type == .flagsChanged {
                        if self.capturesInput { self.syncModifiers(event.modifierFlags) }
                        return false
                    }
                    if self.capturesInput { return self.forwardKey(event) }
                    let code = Int(event.keyCode)
                    guard code == kVK_JIS_Kana || code == kVK_JIS_Eisu else { return false }
                    return self.forwardKey(event)
                }
                return handled ? nil : event
            }
        }

        private func removeKeyMonitor() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }

        override func keyDown(with event: NSEvent) {
            if !forwardKey(event) { super.keyDown(with: event) }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            forwardKey(event) || super.performKeyEquivalent(with: event)
        }

        private func forwardKey(_ event: NSEvent) -> Bool {
            guard controlEnabled, let window, window.isKeyWindow, window.firstResponder === self,
                  window.attachedSheet == nil, event.type == .keyDown,
                  let key = GuestInputFrame.Key(virtualCode: event.keyCode) else { return false }
            let flags = event.modifierFlags
            var modifiers = MacScreenShortcut.modifierKeys.filter { flags.contains($0.flag) }.map(\.modifier)
            if sendShortcuts {
                guard capturesInput else { return false }
                return sendCapturedKey(key, flags: flags, character: event.characters?.first)
            }
            // Keep the viewer's standard window and application commands available.
            if modifiers == [.command], let character = event.charactersIgnoringModifiers?.lowercased(),
               ["w", "n", "m", "h", "q", ","].contains(character) { return false }

            // A pressed pointer may still become a drag, or select a different remote field on release.
            guard NSEvent.pressedMouseButtons == 0, !updates.isDragging, pinchAnchor == nil else { return true }
            if flags.contains(.capsLock), flags.intersection([.command, .control, .option]).isEmpty,
               key.rawValue.count == 1, key.rawValue.first?.isLetter == true, let letter = event.characters?.first {
                if letter.isUppercase { modifiers = [.shift] }
                else if letter.isLowercase { modifiers = [] }
            }
            flushPendingClick()
            sendOrdinaryInput(.key(key, modifiers: modifiers))
            return true
        }

        func display(_ image: CGImage) {
            let size = CGSize(width: image.width, height: image.height)
            if size != imageSize {
                imageSize = size
                updateGeometry()
            }
            videoLayer.contents = image
        }

        override func layout() {
            super.layout()
            updateGeometry()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let cursorTracking { removeTrackingArea(cursorTracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            cursorTracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            updateCapture(at: convert(event.locationInWindow, from: nil))
        }

        override func mouseExited(with event: NSEvent) {
            suspendCapture()
        }

        override func mouseMoved(with event: NSEvent) {
            updateCapture(at: convert(event.locationInWindow, from: nil))
            guard controlEnabled, window?.isKeyWindow == true, pinchAnchor == nil, !updates.isDragging, !directSwipe.hasMultipleFingers,
                  NSEvent.pressedMouseButtons == 0,
                  let location = point(convert(event.locationInWindow, from: nil)) else { return }
            updates.movePointer(to: location)
            if pendingClick == nil { flushUpdates() }
        }

        override func otherMouseDown(with event: NSEvent) {
            if capturesInput, (2...4).contains(event.buttonNumber), point(convert(event.locationInWindow, from: nil)) != nil {
                auxiliaryButtons.insert(event.buttonNumber)
            } else {
                super.otherMouseDown(with: event)
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            guard auxiliaryButtons.remove(event.buttonNumber) != nil, capturesInput,
                  let location = point(convert(event.locationInWindow, from: nil)) else {
                super.otherMouseUp(with: event)
                return
            }
            let press: GuestInputFrame.PointerPress
            switch event.buttonNumber {
            case 2: press = .middleClick
            case 3: press = .backClick
            case 4: press = .forwardClick
            default: super.otherMouseUp(with: event); return
            }
            flushPendingClick()
            syncModifiers(event.modifierFlags)
            sendOrdinaryInput(.modifiedPointer(press, x: location.x, y: location.y, modifiers: remoteModifiers))
        }

        private func updateGeometry() {
            viewport = ScreenViewport(imageSize: imageSize, bounds: bounds, zoom: viewport.zoom, center: viewport.center)
            videoLayer.frame = viewport.imageFrame
            refreshCapture()
        }

        private func point(_ location: CGPoint, clamp: Bool = false) -> CGPoint? {
            let visible = bounds.intersection(viewport.imageFrame)
            guard !visible.isEmpty else { return nil }
            if !clamp { return viewport.normalized(location) }
            let edge = CGPoint(x: min(visible.maxX.nextDown, max(visible.minX, location.x)),
                               y: min(visible.maxY.nextDown, max(visible.minY, location.y)))
            return viewport.normalized(edge)
        }

        @objc private func magnified(_ gesture: NSMagnificationGestureRecognizer) {
            guard !directSwipe.hasMultipleFingers else { return }
            let location = gesture.location(in: self)
            if gesture.state == .began, capturesInput, point(location) != nil {
                flushPendingClick()
                remotePinchScale = 1
            }
            if let previous = remotePinchScale {
                let scale = 1 + gesture.magnification
                if gesture.state == .changed || gesture.state == .ended, scale > 0 {
                    let ratio = scale / previous
                    if ratio >= 1.15 || ratio <= 1 / 1.15 {
                        sendOrdinaryInput(.key(ratio > 1 ? .equal : .minus, modifiers: [.command]))
                        remotePinchScale = scale
                    }
                }
                if [.ended, .cancelled, .failed].contains(gesture.state) { remotePinchScale = nil }
                return
            }
            switch gesture.state {
            case .began:
                pinchAnchor = viewport.normalized(location)
                guard pinchAnchor != nil else { return }
                flushPendingClick()
                finishInteraction()
                pinchStartZoom = viewport.zoom
                fallthrough
            case .changed, .ended:
                guard let pinchAnchor else { return }
                viewport.magnify(to: pinchStartZoom * (1 + gesture.magnification), keeping: pinchAnchor, at: location)
                videoLayer.frame = viewport.imageFrame
                if gesture.state == .ended { self.pinchAnchor = nil }
            case .cancelled, .failed:
                pinchAnchor = nil
            default: break
            }
        }

        private func touchPositions(_ event: NSEvent, phases: NSTouch.Phase) -> [AnyHashable: CGPoint] {
            var points: [AnyHashable: CGPoint] = [:]
            for touch in event.touches(matching: phases, in: self) where touch.type == .indirect {
                guard let id = touch.identity as? AnyHashable else { continue }
                let p = touch.normalizedPosition
                let size = swipeMode == .direct ? CGSize(width: 1, height: 1) : touch.deviceSize
                points[id] = CGPoint(x: p.x * size.width, y: (1 - p.y) * size.height)
            }
            return points
        }

        private func updateTouchDelivery() {
            // AppKit assigns the entire sequence to a view when the first finger lands.
            allowedTouchTypes = controlEnabled && swipeMode != nil ? [.indirect] : []
        }

        override func touchesBegan(with event: NSEvent) {
            if sendShortcuts { refreshCapture() }
            let fresh = event.touches(matching: .began, in: self).count == event.touches(matching: .touching, in: self).count
            trackTouches(event, beginsSequence: fresh)
        }

        override func touchesMoved(with event: NSEvent) {
            trackTouches(event)
        }

        override func touchesEnded(with event: NSEvent) {
            trackTouches(event, remainingAfterLift: event.touches(matching: .touching, in: self).count)
        }

        private func trackTouches(_ event: NSEvent, beginsSequence: Bool = false, remainingAfterLift: Int? = nil) {
            guard eligibleWindow, pointerOverImage, !updates.isDragging else { cancelSwipe(); return }
            let phases: NSTouch.Phase = remainingAfterLift == nil ? .touching : [.touching, .ended]
            handleSwipe(touchPositions(event, phases: phases), beginsSequence: beginsSequence, remainingAfterLift: remainingAfterLift)
        }

        func handleSwipe(_ points: [AnyHashable: CGPoint], beginsSequence: Bool = false, remainingAfterLift: Int? = nil) {
            guard let swipeMode else { return }
            if beginsSequence {
                cancelSwipe()
                trackingSwipe = true
            }
            guard trackingSwipe else { return }
            switch swipeMode {
            case .shortcut:
                if let remainingAfterLift {
                    if let action = swipe.ended(at: points, remaining: remainingAfterLift) {
                        flushPendingClick()
                        send(.systemAction(action))
                    }
                } else {
                    swipe.track(points)
                }
            case .direct:
                guard remoteModifiers.isEmpty else { cancelSwipe(); return }
                let samples = directSwipe.sample(points, remainingAfterLift: remainingAfterLift)
                for sample in samples {
                    if sample.phase == .began {
                        // Finish earlier clicks before the host takes the contacts.
                        flushPendingClick()
                        finishInteraction()
                        remotePinchScale = nil
                        pinchAnchor = nil
                    }
                    for frame in directUpdates.accept(sample, at: ProcessInfo.processInfo.systemUptime) {
                        send(.trackpad(frame))
                    }
                }
                flushUpdates()
            }
            if remainingAfterLift == 0 { cancelSwipe() }
        }

        override func touchesCancelled(with event: NSEvent) { cancelSwipe() }

        private func cancelSwipe() {
            if directUpdates.hasActiveContacts { send(.trackpad(.init(phase: .cancelled, contacts: []))) }
            directSwipe = MacDirectTrackpadSwipe()
            directUpdates = ScreenTrackpadUpdates()
            swipe = MacScreenTrackpadSwipe()
            trackingSwipe = false
        }

        @objc private func clicked(_ recognizer: NSClickGestureRecognizer) {
            guard controlEnabled, pinchAnchor == nil, recognizer.state == .ended,
                  let point = point(recognizer.location(in: self)) else { return }
            window?.makeFirstResponder(self)
            if capturesInput { syncModifiers(NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags) }
            updates.discardPointer()
            if let scroll = updates.finishScroll() { sendOrdinaryInput(scroll) }
            if recognizer === secondary {
                flushPendingClick()
                sendOrdinaryInput(.secondaryClick(x: point.x, y: point.y))
            } else if click.clickCount.isMultiple(of: 2), pendingClick != nil {
                cancelPendingClick()
                sendOrdinaryInput(.doubleClick(x: point.x, y: point.y))
            } else {
                flushPendingClick()
                pendingClick = point
                // Typing completes the click immediately so the host selects the field before receiving its first key.
                clickTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                    self?.flushPendingClick()
                }
            }
        }

        private func flushPendingClick() {
            guard let point = pendingClick else { return }
            cancelPendingClick()
            sendOrdinaryInput(.click(x: point.x, y: point.y))
            flushUpdates()
        }

        private func cancelPendingClick() {
            clickTimer?.cancel()
            clickTimer = nil
            pendingClick = nil
        }

        @objc private func dragged(_ recognizer: NSPanGestureRecognizer) {
            guard controlEnabled, pinchAnchor == nil else { return }
            let location = recognizer.location(in: self)
            switch recognizer.state {
            case .began:
                let delta = recognizer.translation(in: self)
                guard let origin = point(CGPoint(x: location.x - delta.x, y: location.y - delta.y)),
                      let frame = updates.beginDrag(at: origin) else { return }
                flushPendingClick()
                window?.makeFirstResponder(self)
                if capturesInput { syncModifiers(NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags) }
                if let scroll = updates.finishScroll() { sendOrdinaryInput(scroll) }
                sendOrdinaryInput(frame)
                fallthrough
            case .changed:
                if let position = point(location, clamp: true) { updates.moveDrag(to: position); flushUpdates() }
            case .ended, .cancelled, .failed:
                if let position = point(location, clamp: true) { updates.moveDrag(to: position) }
                for frame in updates.finishDrag() { sendOrdinaryInput(frame) }
            default: break
            }
        }

        override func scrollWheel(with event: NSEvent) {
            guard pinchAnchor == nil, !swipe.hasMultipleFingers, !directSwipe.hasMultipleFingers else { return }
            flushPendingClick()
            let delta = CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
            if !capturesInput && viewport.zoom > 1 && event.hasPreciseScrollingDeltas {
                viewport.pan(by: delta)
                videoLayer.frame = viewport.imageFrame
                return
            }
            guard controlEnabled else { return }
            guard let position = point(convert(event.locationInWindow, from: nil)) else { return }
            if capturesInput { syncModifiers(event.modifierFlags) }
            updates.accumulateScroll(at: position, delta: delta)
            flushUpdates()
        }

        private func flushUpdates() {
            let now = ProcessInfo.processInfo.systemUptime
            if let frame = updates.takeUpdate(at: now) { sendOrdinaryInput(frame) }
            if let frame = directUpdates.takeUpdate(at: now) { send(.trackpad(frame)) }
            guard timer == nil, updates.hasPendingUpdate || directUpdates.hasPendingUpdate else { return }
            let delay = directUpdates.hasPendingUpdate ? directUpdates.delayUntilNextUpdate(at: now) : updates.delayUntilNextUpdate(at: now)
            timer = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                self?.timer = nil
                self?.flushUpdates()
            }
        }

        func finishInteraction() {
            cancelPendingClick()
            timer?.cancel()
            timer = nil
            updates.discardPointer()
            updates.discardScroll()
            for frame in updates.finishDrag() { sendOrdinaryInput(frame) }
        }
    }
}
