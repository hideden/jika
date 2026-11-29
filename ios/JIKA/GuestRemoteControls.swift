import QuartzCore
import SwiftUI
import UIKit

@MainActor
struct GuestRemoteTouchSurface: UIViewRepresentable {
    let image: CGImage
    let controlEnabled: Bool
    var cursorMode: GuestCursorMode = .embedded
    var remoteCursor: CGPoint?
    let didPresentImage: (CGImage) -> Void
    let send: (GuestInputFrame) -> Void

    func makeUIView(context: Context) -> TouchView { TouchView(frame: .zero) }

    func updateUIView(_ view: TouchView, context: Context) {
        view.send = send
        view.update(image: image, controlEnabled: controlEnabled, cursorMode: cursorMode, remoteCursor: remoteCursor)
        didPresentImage(image)
    }

    static func dismantleUIView(_ view: TouchView, coordinator: ()) {
        view.endInteraction()
        view.invalidateDisplayLink()
        view.send = { _ in }
    }

    final class TouchView: UIView, UIGestureRecognizerDelegate {
        var send: (GuestInputFrame) -> Void = { _ in }
        private let imageLayer = CALayer()
        private let cursorLayer = CAShapeLayer()
        private var cursorMode: GuestCursorMode = .embedded
        private var remoteCursor: CGPoint?
        private var predictedCursor: CGPoint?
        private var predictionDeadline: CFTimeInterval = 0
        private var imageSize = CGSize.zero
        private var viewport = ScreenViewport(imageSize: .zero, bounds: .zero)
        private var controlEnabled = false
        private var updates = GuestGestureUpdates()
        private var lastPointerPoint: CGPoint?
        private var previousBounds = CGRect.zero
        private var displayLink: CADisplayLink?
        private lazy var twoFinger = ScreenTwoFingerGesture(target: self, action: #selector(twoFingersMoved(_:)))
        private var gestureZoom: CGFloat = 1
        private var gestureAnchor: CGPoint?
        private var lastCentroid: CGPoint?
        private var scrollsRemote = false

        @MainActor
        private final class DisplayLinkTarget: NSObject {
            weak var view: TouchView?

            init(view: TouchView) { self.view = view }

            @objc func step(_ link: CADisplayLink) {
                guard let view else {
                    link.invalidate()
                    return
                }
                view.displayStep(at: link.timestamp)
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            imageLayer.contentsGravity = .resize
            imageLayer.masksToBounds = true
            layer.addSublayer(imageLayer)
            // The tip is at (1,1). The outline remains visible over light and dark desktops.
            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: 1, y: 1))
            for point in [CGPoint(x: 1, y: 18), CGPoint(x: 5.6, y: 13.6), CGPoint(x: 9.4, y: 21),
                          CGPoint(x: 12.5, y: 19.5), CGPoint(x: 8.8, y: 12.5), CGPoint(x: 15.5, y: 12.2)] {
                arrow.addLine(to: point)
            }
            arrow.closeSubpath()
            cursorLayer.path = arrow
            cursorLayer.bounds = CGRect(x: 0, y: 0, width: 17, height: 22)
            cursorLayer.anchorPoint = CGPoint(x: 1 / 17.0, y: 1 / 22.0)
            cursorLayer.fillColor = UIColor.black.cgColor
            cursorLayer.strokeColor = UIColor.white.cgColor
            cursorLayer.lineWidth = 1.4
            cursorLayer.lineJoin = .round
            cursorLayer.isHidden = true
            imageLayer.addSublayer(cursorLayer)
            isMultipleTouchEnabled = true
            isAccessibilityElement = true
            accessibilityTraits = .image
            accessibilityLabel = L("Mac の共有画面")
            accessibilityHint = L("1本指でなぞってカーソルを移動します。タップでクリック、長押ししたまま動かすとドラッグできます。")
            accessibilityIdentifier = "screen.image"

            let click = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            let doubleClick = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            doubleClick.numberOfTapsRequired = 2
            let secondaryClick = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            secondaryClick.numberOfTouchesRequired = 2
            let pointer = UIPanGestureRecognizer(target: self, action: #selector(pointerMoved(_:)))
            pointer.maximumNumberOfTouches = 1
            let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragged(_:)))
            drag.minimumPressDuration = 0.35
            drag.allowableMovement = 6
            pointer.require(toFail: drag)
            twoFinger.onSecondTouch = { [weak self] in self?.endInteraction() }
            click.require(toFail: doubleClick)
            click.require(toFail: pointer)
            click.require(toFail: secondaryClick)
            doubleClick.require(toFail: pointer)
            doubleClick.require(toFail: secondaryClick)
            click.require(toFail: drag)
            doubleClick.require(toFail: drag)
            for tap in [click, doubleClick, secondaryClick] { tap.require(toFail: twoFinger) }
            for gesture in [click, doubleClick, secondaryClick, pointer, drag, twoFinger] as [UIGestureRecognizer] {
                gesture.delegate = self
                addGestureRecognizer(gesture)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        deinit { displayLink?.invalidate() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                endInteraction()
                predictedCursor = nil
                displayCursor()
                invalidateDisplayLink()
            }
        }

        func update(image: CGImage, controlEnabled: Bool, cursorMode: GuestCursorMode = .embedded, remoteCursor: CGPoint? = nil) {
            if self.controlEnabled && !controlEnabled { endInteraction() }
            if self.cursorMode != cursorMode || !controlEnabled { predictedCursor = nil }
            self.controlEnabled = controlEnabled
            self.cursorMode = cursorMode
            self.remoteCursor = remoteCursor
            let size = CGSize(width: image.width, height: image.height)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Cursor telemetry can arrive between video frames.
            if (imageLayer.contents as AnyObject?) !== image { imageLayer.contents = image }
            if imageSize != size {
                imageSize = size
                rebuildViewport()
            } else {
                displayCursor()
            }
            CATransaction.commit()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard previousBounds != bounds else { return }
            previousBounds = bounds
            endInteraction()
            rebuildViewport()
        }

        private func rebuildViewport() {
            viewport = ScreenViewport(imageSize: imageSize, bounds: bounds, zoom: viewport.zoom, center: viewport.center)
            displayViewport()
        }

        private func displayViewport() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.frame = viewport.imageFrame
            displayCursor()
            CATransaction.commit()
        }

        private func displayCursor() {
            let position = predictedCursor ?? remoteCursor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard cursorMode == .local, let position,
                  position.x.isFinite, position.y.isFinite, (0...1).contains(position.x), (0...1).contains(position.y),
                  !imageLayer.bounds.isEmpty else {
                cursorLayer.isHidden = true
                return
            }
            cursorLayer.position = CGPoint(x: position.x * imageLayer.bounds.width, y: position.y * imageLayer.bounds.height)
            cursorLayer.isHidden = false
            cursorLayer.contentsScale = traitCollection.displayScale
        }

        // Render this touch in the same UIKit callback. A short grace period masks older
        // host samples in flight; afterward the actual Mac pointer owns the position again.
        func sendPointer(_ frame: GuestInputFrame, at point: CGPoint) {
            guard controlEnabled else { return }
            if cursorMode == .local {
                predictedCursor = point
                predictionDeadline = CACurrentMediaTime() + 0.2
                displayCursor()
                refreshDisplayLink()
            }
            send(frame)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if recognizer === twoFinger { return true }
            return controlEnabled && viewport.normalized(touch.location(in: self)) != nil
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            if recognizer === twoFinger { return viewport.normalized(twoFinger.startCentroid) != nil }
            if recognizer is UIPanGestureRecognizer || recognizer is UILongPressGestureRecognizer {
                return controlEnabled && !twoFinger.hasTwoTouches
            }
            return controlEnabled
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // A second finger may arrive during a drag. Release that drag and let the pinch take over.
            guard recognizer === twoFinger || other === twoFinger else { return false }
            let single = recognizer === twoFinger ? other : recognizer
            return single is UIPanGestureRecognizer || single is UILongPressGestureRecognizer
        }

        @objc private func tapped(_ tap: UITapGestureRecognizer) {
            guard controlEnabled, tap.state == .recognized, let point = viewport.normalized(tap.location(in: self)) else { return }
            finishScroll()
            refreshDisplayLink()
            let (x, y) = (Double(point.x), Double(point.y))
            switch (tap.numberOfTouchesRequired, tap.numberOfTapsRequired) {
            case (1, 1): sendPointer(.click(x: x, y: y), at: point)
            case (1, 2): sendPointer(.doubleClick(x: x, y: y), at: point)
            case (2, 1): sendPointer(.secondaryClick(x: x, y: y), at: point)
            default: break
            }
        }

        @objc private func pointerMoved(_ pan: UIPanGestureRecognizer) {
            guard controlEnabled, !twoFinger.hasTwoTouches else { return }
            switch pan.state {
            case .began:
                guard let point = viewport.normalized(pan.location(in: self)) else { return }
                finishScroll()
                lastPointerPoint = point
                sendPointer(.movePointer(x: point.x, y: point.y), at: point)
            case .changed, .ended:
                if let lastPointerPoint, let point = viewport.normalized(pan.location(in: self)), lastPointerPoint != point {
                    self.lastPointerPoint = point
                    sendPointer(.movePointer(x: point.x, y: point.y), at: point)
                }
                if pan.state == .ended { lastPointerPoint = nil }
            case .cancelled, .failed:
                lastPointerPoint = nil
            default: break
            }
        }

        @objc private func dragged(_ press: UILongPressGestureRecognizer) {
            guard controlEnabled, !twoFinger.hasTwoTouches else { return }
            let location = press.location(in: self)
            switch press.state {
            case .began:
                guard let point = viewport.normalized(location), let down = updates.beginDrag(at: point) else { return }
                finishScroll()
                sendPointer(down, at: point)
            case .changed:
                sendDragPosition(location)
            case .ended:
                sendDragPosition(location)
                finishDrag()
            case .cancelled, .failed:
                finishDrag()
            default:
                break
            }
            refreshDisplayLink()
        }

        private func sendDragPosition(_ location: CGPoint) {
            guard updates.isDragging, let point = viewport.normalized(location) else { return }
            updates.moveDrag(to: point)
            // UIKit already delivers a fresh position. Waiting for the next video refresh
            // adds latency and loses intermediate samples when the viewer draws slowly.
            if let frame = updates.takeDragUpdate() { sendPointer(frame, at: point) }
        }

        private func finishDrag() {
            for frame in updates.finishDrag() { send(frame) }
        }

        private func finishScroll() {
            if let frame = updates.finishScroll() { send(frame) }
        }

        func endInteraction() {
            lastPointerPoint = nil
            finishDrag()
            gestureAnchor = nil
            lastCentroid = nil
            scrollsRemote = false
            updates.discardScroll()
            refreshDisplayLink()
        }

        @objc private func twoFingersMoved(_ gesture: ScreenTwoFingerGesture) {
            switch gesture.state {
            case .began:
                gestureZoom = viewport.zoom
                gestureAnchor = viewport.normalized(gesture.startCentroid)
                lastCentroid = gesture.startCentroid
                scrollsRemote = gesture.motion == .pan && viewport.zoom == 1 && controlEnabled
                fallthrough
            case .changed, .ended:
                guard let anchor = gestureAnchor, let previous = lastCentroid else { return }
                let centroid = gesture.centroid
                let delta = CGPoint(x: centroid.x - previous.x, y: centroid.y - previous.y)
                lastCentroid = centroid
                if gesture.motion == .pinch {
                    viewport.magnify(to: gestureZoom * gesture.scale, keeping: anchor, at: centroid)
                    displayViewport()
                } else if scrollsRemote && controlEnabled, let point = viewport.normalized(centroid) {
                    updates.accumulateScroll(at: point, delta: delta)
                } else if viewport.zoom > 1 {
                    viewport.pan(by: delta)
                    displayViewport()
                }
                if gesture.state == .ended {
                    // Let the display link deliver the final bounded scroll deltas after lift.
                    gestureAnchor = nil
                    lastCentroid = nil
                    scrollsRemote = false
                }
            case .cancelled, .failed:
                endInteraction()
            default:
                break
            }
            refreshDisplayLink()
        }

        private func displayStep(at timestamp: TimeInterval) {
            if predictedCursor != nil && timestamp >= predictionDeadline {
                predictedCursor = nil
                displayCursor()
            }
            if let frame = updates.takeUpdate(at: timestamp) { send(frame) }
            refreshDisplayLink()
        }

        private func refreshDisplayLink() {
            guard window != nil, updates.hasPendingUpdate || predictedCursor != nil else {
                displayLink?.isPaused = true
                return
            }
            if displayLink == nil {
                let target = DisplayLinkTarget(view: self)
                let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.step(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                displayLink = link
                link.add(to: .main, forMode: .common)
            }
            displayLink?.isPaused = false
        }

        func invalidateDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
        }
    }
}

// Decide from the same two touches whether the user is changing their span or moving them
// in parallel. Competing UIKit pan and pinch recognizers can otherwise scroll the Mac
// before the pinch wins, particularly when one finger stays in place.
private final class ScreenTwoFingerGesture: UIGestureRecognizer {
    enum Motion { case pinch, pan }
    private(set) var motion: Motion?
    private(set) var startCentroid = CGPoint.zero
    private(set) var centroid = CGPoint.zero
    private(set) var scale: CGFloat = 1
    var onSecondTouch: (() -> Void)?
    var hasTwoTouches: Bool { fingers.count == 2 }

    private var fingers = Set<UITouch>()
    private var startSpan: CGFloat = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        fingers.formUnion(touches)
        guard fingers.count <= 2 else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        if let pair = measurement {
            startCentroid = pair.center
            centroid = pair.center
            startSpan = pair.span
            onSecondTouch?()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let pair = measurement, startSpan > 0 else { return }
        centroid = pair.center
        scale = pair.span / startSpan
        if state == .possible {
            let travel = hypot(centroid.x - startCentroid.x, centroid.y - startCentroid.y)
            let spread = abs(pair.span - startSpan)
            // A pinch with one stationary finger changes the span faster than the midpoint.
            if spread >= 6 && spread >= travel {
                motion = .pinch
            } else if travel >= 10 && travel > spread {
                motion = .pan
            } else {
                return
            }
            state = .began
        } else if state == .began || state == .changed {
            state = .changed
        }
    }

    private var measurement: (center: CGPoint, span: CGFloat)? {
        guard fingers.count == 2, let first = fingers.first, let second = fingers.first(where: { $0 !== first }) else { return nil }
        let a = first.location(in: view)
        let b = second.location(in: view)
        return (CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), hypot(a.x - b.x, a.y - b.y))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let pair = measurement, startSpan > 0 {
            centroid = pair.center
            scale = pair.span / startSpan
        }
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .possible ? .failed : .cancelled
    }

    override func reset() {
        super.reset()
        fingers.removeAll()
        startSpan = 0
        scale = 1
        motion = nil
    }
}
