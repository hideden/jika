import AppKit
import SwiftUI

@MainActor
struct MacRemoteControlSurface: NSViewRepresentable {
    let image: CGImage
    let controlEnabled: Bool
    let send: (GuestInputFrame) -> Void

    func makeNSView(context: Context) -> PointerView { PointerView() }
    func updateNSView(_ view: PointerView, context: Context) {
        view.send = send
        view.controlEnabled = controlEnabled
        view.display(image)
    }
    static func dismantleNSView(_ view: PointerView, coordinator: ()) { view.finishInteraction() }

    final class PointerView: NSView, NSGestureRecognizerDelegate {
        var send: (GuestInputFrame) -> Void = { _ in }
        var controlEnabled = false {
            didSet { if oldValue && !controlEnabled { finishInteraction() } }
        }
        private let videoLayer = CALayer()
        private var imageSize = CGSize.zero
        private var viewport = ScreenViewport(imageSize: .zero, bounds: .zero)
        private var pinchAnchor: CGPoint?
        private var pinchStartZoom: CGFloat = 1
        private var updates = GuestGestureUpdates()
        private var timer: Task<Void, Never>?
        private let click = NSClickGestureRecognizer()
        private let doubleClick = NSClickGestureRecognizer()
        private let secondary = NSClickGestureRecognizer()
        private let drag = NSPanGestureRecognizer()
        private var cursorTracking: NSTrackingArea?

        override var isFlipped: Bool { true }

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

            doubleClick.numberOfClicksRequired = 2
            secondary.buttonMask = 2
            for recognizer in [click, doubleClick, secondary, drag] as [NSGestureRecognizer] {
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
            (gestureRecognizer === click && other === doubleClick) ||
                ((gestureRecognizer === click || gestureRecognizer === doubleClick) && other === drag)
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
            flushUpdates()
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
            updates.discardPointer()
            if let scroll = updates.finishScroll() { send(scroll) }
            if recognizer === secondary { send(.secondaryClick(x: point.x, y: point.y)) }
            else if recognizer === doubleClick { send(.doubleClick(x: point.x, y: point.y)) }
            else { send(.click(x: point.x, y: point.y)) }
        }

        @objc private func dragged(_ recognizer: NSPanGestureRecognizer) {
            guard controlEnabled, pinchAnchor == nil else { return }
            let location = recognizer.location(in: self)
            switch recognizer.state {
            case .began:
                let delta = recognizer.translation(in: self)
                guard let origin = point(CGPoint(x: location.x - delta.x, y: location.y - delta.y)),
                      let frame = updates.beginDrag(at: origin) else { return }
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
            timer?.cancel()
            timer = nil
            updates.discardPointer()
            updates.discardScroll()
            for frame in updates.finishDrag() { send(frame) }
        }
    }
}
