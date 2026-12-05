import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
struct MacRemoteControlSurface: NSViewRepresentable {
    let image: CGImage
    let inputGrant: UUID?
    let send: (GuestInputFrame) -> Void

    func makeNSView(context: Context) -> PointerView { PointerView() }
    func updateNSView(_ view: PointerView, context: Context) {
        view.inputGrant = inputGrant
        view.send = send
        view.display(image)
    }
    static func dismantleNSView(_ view: PointerView, coordinator: ()) {
        view.removeInputModeKeyMonitor()
        view.finishInteraction()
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
        var inputGrant: UUID? {
            didSet {
                guard oldValue != inputGrant else { return }
                toolTip = controlEnabled ? L("screen.keyboard.click.to.type") : nil
                finishInteraction()
                // A mouse press can span a grant change. Start the new grant with fresh recognizers.
                for recognizer in [click, secondary, drag] as [NSGestureRecognizer] {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = controlEnabled
                }
                if window?.firstResponder === self { window?.makeFirstResponder(nil) }
                updateInputModeKeyMonitor()
            }
        }
        private var controlEnabled: Bool { inputGrant != nil }
        private let videoLayer = CALayer()
        private var imageSize = CGSize.zero
        private var viewport = ScreenViewport(imageSize: .zero, bounds: .zero)
        private var pinchAnchor: CGPoint?
        private var pinchStartZoom: CGFloat = 1
        private var updates = GuestGestureUpdates()
        private var timer: Task<Void, Never>?
        private let click = PrimaryClick()
        private var pendingClick: CGPoint?
        private var clickTimer: Task<Void, Never>?
        private let secondary = NSClickGestureRecognizer()
        private let drag = NSPanGestureRecognizer()
        private var cursorTracking: NSTrackingArea?
        private var inputModeKeyMonitor: Any?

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
            updateInputModeKeyMonitor()
        }

        private func updateInputModeKeyMonitor() {
            guard controlEnabled, window != nil else {
                removeInputModeKeyMonitor()
                return
            }
            guard inputModeKeyMonitor == nil else { return }
            // AppKit can switch input sources before it calls the view's keyDown.
            inputModeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, event.window === window else { return false }
                    let code = Int(event.keyCode)
                    guard code == kVK_JIS_Kana || code == kVK_JIS_Eisu else { return false }
                    return self.forwardKey(event)
                }
                return handled ? nil : event
            }
        }

        func removeInputModeKeyMonitor() {
            if let inputModeKeyMonitor { NSEvent.removeMonitor(inputModeKeyMonitor) }
            inputModeKeyMonitor = nil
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
            send(.key(key, modifiers: modifiers))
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
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            cursorTracking = area
        }

        override func mouseMoved(with event: NSEvent) {
            guard controlEnabled, window?.isKeyWindow == true, pinchAnchor == nil, !updates.isDragging,
                  NSEvent.pressedMouseButtons == 0,
                  let location = point(convert(event.locationInWindow, from: nil)) else { return }
            updates.movePointer(to: location)
            if pendingClick == nil { flushUpdates() }
        }

        private func updateGeometry() {
            viewport = ScreenViewport(imageSize: imageSize, bounds: bounds, zoom: viewport.zoom, center: viewport.center)
            videoLayer.frame = viewport.imageFrame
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
            let location = gesture.location(in: self)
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

        @objc private func clicked(_ recognizer: NSClickGestureRecognizer) {
            guard controlEnabled, pinchAnchor == nil, recognizer.state == .ended,
                  let point = point(recognizer.location(in: self)) else { return }
            window?.makeFirstResponder(self)
            updates.discardPointer()
            if let scroll = updates.finishScroll() { send(scroll) }
            if recognizer === secondary {
                flushPendingClick()
                send(.secondaryClick(x: point.x, y: point.y))
            } else if click.clickCount.isMultiple(of: 2), pendingClick != nil {
                cancelPendingClick()
                send(.doubleClick(x: point.x, y: point.y))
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
            send(.click(x: point.x, y: point.y))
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
                if let scroll = updates.finishScroll() { send(scroll) }
                send(frame)
                fallthrough
            case .changed:
                if let position = point(location, clamp: true) { updates.moveDrag(to: position); flushUpdates() }
            case .ended, .cancelled, .failed:
                if let position = point(location, clamp: true) { updates.moveDrag(to: position) }
                for frame in updates.finishDrag() { send(frame) }
            default: break
            }
        }

        override func scrollWheel(with event: NSEvent) {
            guard pinchAnchor == nil else { return }
            flushPendingClick()
            let delta = CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
            if viewport.zoom > 1 && event.hasPreciseScrollingDeltas {
                viewport.pan(by: delta)
                videoLayer.frame = viewport.imageFrame
                return
            }
            guard controlEnabled else { return }
            guard let position = point(convert(event.locationInWindow, from: nil)) else { return }
            updates.accumulateScroll(at: position, delta: delta)
            flushUpdates()
        }

        private func flushUpdates() {
            let now = ProcessInfo.processInfo.systemUptime
            if let frame = updates.takeUpdate(at: now) { send(frame) }
            guard updates.hasPendingUpdate, timer == nil else { return }
            let delay = updates.delayUntilNextUpdate(at: now)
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
            for frame in updates.finishDrag() { send(frame) }
        }
    }
}
