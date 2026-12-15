import QuartzCore
import SwiftUI
import UIKit

@MainActor
struct GuestRemoteTouchSurface: UIViewRepresentable {
    let image: CGImage
    let controlEnabled: Bool
    var inputGrant: UUID?
    var swipeMode: ScreenSwipeMode?
    var cursorMode: GuestCursorMode = .embedded
    var remoteCursor: CGPoint?
    let didPresentImage: (CGImage) -> Void
    let didChangeZoom: (CGFloat) -> Void
    let didChangePanning: (Bool) -> Void
    let send: (GuestInputFrame) -> Void

    func makeUIView(context: Context) -> TouchView { TouchView(frame: .zero) }

    func updateUIView(_ view: TouchView, context: Context) {
        view.didChangeZoom = didChangeZoom
        view.didChangePanning = didChangePanning
        view.update(image: image, controlEnabled: controlEnabled && context.environment.isEnabled,
                    inputGrant: inputGrant, swipeMode: swipeMode,
                    cursorMode: cursorMode, remoteCursor: remoteCursor)
        view.send = send
        didPresentImage(image)
    }

    static func dismantleUIView(_ view: TouchView, coordinator: ()) {
        view.endInteraction()
        view.invalidateDisplayLink()
        view.send = { _ in }
        view.didChangeZoom = { _ in }
        view.didChangePanning = { _ in }
    }

    final class TouchView: UIView, UIGestureRecognizerDelegate {
        var send: (GuestInputFrame) -> Void = { _ in }
        var didChangeZoom: (CGFloat) -> Void = { _ in }
        var didChangePanning: (Bool) -> Void = { _ in }
        private let imageLayer = CALayer()
        private let cursorLayer = CAShapeLayer()
        private var cursorMode: GuestCursorMode = .embedded
        private var remoteCursor: CGPoint?
        private var predictedCursor: CGPoint?
        private var predictionDeadline: CFTimeInterval = 0
        private var imageSize = CGSize.zero
        private var viewport = ScreenViewport(imageSize: .zero, bounds: .zero)
        private var controlEnabled = false
        private var inputGrant: UUID?
        private var directUpdates = ScreenTrackpadUpdates()
        private var updates = GuestGestureUpdates()
        private var lastPointerPoint: CGPoint?
        private var previousBounds = CGRect.zero
        private var displayLink: CADisplayLink?
        private lazy var multiFinger = ScreenMultiFingerGesture(target: self, action: #selector(fingersMoved(_:)))
        private var gestureZoom: CGFloat = 1
        private var gestureAnchor: CGPoint?
        private var lastCentroid: CGPoint?
        private var scrollsRemote = false
        private var isPanning = false {
            didSet { if oldValue != isPanning { didChangePanning(isPanning) } }
        }

        override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
            multiFinger.swipeMode != nil ? .none : super.editingInteractionConfiguration
        }

        @MainActor
        private final class DisplayLinkTarget: NSObject {
            weak var view: TouchView?

            init(view: TouchView) { self.view = view }

            @objc func step(_ link: CADisplayLink) {
                guard let view else {
                    link.invalidate()
                    return
                }
                view.displayStep(at: CACurrentMediaTime())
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
            accessibilityLabel = L("screen.sharing.mac.display")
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
            multiFinger.onMultiTouch = { [weak self] in self?.stopPointerAndScroll() }
            multiFinger.canHoldToPan = { [weak self] in
                guard let self else { return false }
                return self.controlEnabled && self.viewport.zoom > 1
            }
            multiFinger.onTrackpad = { [weak self] sample in
                guard let self, self.controlEnabled else { return }
                for frame in self.directUpdates.accept(sample, at: CACurrentMediaTime()) {
                    self.send(.trackpad(frame))
                }
                self.refreshDisplayLink()
            }
            click.require(toFail: doubleClick)
            click.require(toFail: pointer)
            click.require(toFail: secondaryClick)
            doubleClick.require(toFail: pointer)
            doubleClick.require(toFail: secondaryClick)
            click.require(toFail: drag)
            doubleClick.require(toFail: drag)
            for tap in [click, doubleClick, secondaryClick] { tap.require(toFail: multiFinger) }
            for gesture in [click, doubleClick, secondaryClick, pointer, drag, multiFinger] as [UIGestureRecognizer] {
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

        func update(image: CGImage, controlEnabled: Bool, inputGrant: UUID? = nil, swipeMode: ScreenSwipeMode? = nil,
                    cursorMode: GuestCursorMode = .embedded, remoteCursor: CGPoint? = nil) {
            let effectiveMode = controlEnabled ? swipeMode : nil
            let swipeChanged = multiFinger.swipeMode != effectiveMode
            if (self.controlEnabled && !controlEnabled) || self.inputGrant != inputGrant || swipeChanged {
                endInteraction()
            }
            self.inputGrant = inputGrant
            multiFinger.swipeMode = effectiveMode
            if self.controlEnabled != controlEnabled || swipeChanged || accessibilityHint == nil {
                switch effectiveMode {
                case .direct: accessibilityHint = L(.screenGestureControlDirectHint(3))
                case .shortcut: accessibilityHint = L(.screenGestureControlHint(3))
                case nil: accessibilityHint = controlEnabled ? L("screen.gesture.control.basic.hint") : L("screen.gesture.zoom.hint")
                }
            }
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
            }
            switch frame {
            case .movePointer: updates.movePointer(to: point)
            case .moveDrag: updates.moveDrag(to: point)
            default:
                // Buttons carry their own position. A queued hover must not move the pointer after a click.
                updates.discardPointer()
                send(frame)
                refreshDisplayLink()
                return
            }
            // Send an eligible sample in this touch callback. The display link drains the last
            // coalesced position even when no additional touch or video frame arrives.
            sendPendingUpdate(at: CACurrentMediaTime())
            refreshDisplayLink()
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if recognizer === multiFinger { return true }
            return controlEnabled && viewport.normalized(touch.location(in: self)) != nil
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            if recognizer === multiFinger {
                return (!multiFinger.isSystemGesture || controlEnabled) && viewport.normalized(multiFinger.startCentroid) != nil
            }
            if recognizer is UIPanGestureRecognizer || recognizer is UILongPressGestureRecognizer {
                return controlEnabled && !multiFinger.hasMultipleTouches
            }
            return controlEnabled
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // A second finger may arrive during a drag. Release that drag and let the pinch take over.
            guard recognizer === multiFinger || other === multiFinger else { return false }
            let single = recognizer === multiFinger ? other : recognizer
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
            guard controlEnabled, !multiFinger.hasMultipleTouches else { return }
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
                if pan.state == .ended {
                    lastPointerPoint = nil
                    if let final = updates.takePointerUpdate() { send(final) }
                }
            case .cancelled, .failed:
                lastPointerPoint = nil
                updates.discardPointer()
            default: break
            }
        }

        @objc private func dragged(_ press: UILongPressGestureRecognizer) {
            guard controlEnabled, !multiFinger.hasMultipleTouches else { return }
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
            sendPointer(.moveDrag(x: point.x, y: point.y), at: point)
        }

        private func finishDrag() {
            for frame in updates.finishDrag() { send(frame) }
        }

        private func finishScroll() {
            if let frame = updates.finishScroll() { send(frame) }
        }

        func endInteraction() {
            multiFinger.cancelInteraction()
            stopPointerAndScroll()
        }

        private func stopPointerAndScroll() {
            lastPointerPoint = nil
            updates.discardPointer()
            finishDrag()
            gestureAnchor = nil
            lastCentroid = nil
            scrollsRemote = false
            isPanning = false
            updates.discardScroll()
            refreshDisplayLink()
        }

        @objc private func fingersMoved(_ gesture: ScreenMultiFingerGesture) {
            if gesture.isSystemGesture {
                if gesture.state == .ended, controlEnabled, let action = gesture.systemAction {
                    send(.systemAction(action))
                }
                return
            }
            guard let motion = gesture.motion else { return }
            updateTwoFingerGesture(gesture.state, motion: motion, start: gesture.startCentroid,
                                   centroid: gesture.centroid, scale: gesture.scale)
            if gesture.waitingForLift { isPanning = false }
        }

        func updateTwoFingerGesture(_ state: UIGestureRecognizer.State, motion: ScreenTwoFingerMotion.Kind, start: CGPoint,
                                    centroid: CGPoint, scale: CGFloat) {
            switch state {
            case .began:
                gestureZoom = viewport.zoom
                gestureAnchor = viewport.normalized(start)
                lastCentroid = start
                scrollsRemote = motion == .pan && controlEnabled
                isPanning = motion != .pinch && !scrollsRemote && gestureZoom > 1 && gestureAnchor != nil
                // Older hosts route wheel events using the viewer's coordinate.
                // Prefer the known pointer and keep that coordinate fixed for the swipe.
                if scrollsRemote, gestureAnchor != nil, let cursor = predictedCursor ?? remoteCursor {
                    gestureAnchor = cursor
                }
                fallthrough
            case .changed, .ended:
                guard let anchor = gestureAnchor, let previous = lastCentroid else { return }
                let delta = CGPoint(x: centroid.x - previous.x, y: centroid.y - previous.y)
                lastCentroid = centroid
                if motion == .pinch {
                    let previousZoom = viewport.zoom
                    viewport.magnify(to: gestureZoom * scale, keeping: anchor, at: centroid)
                    displayViewport()
                    if viewport.zoom != previousZoom { didChangeZoom(viewport.zoom) }
                } else if scrollsRemote && controlEnabled {
                    updates.accumulateScroll(at: anchor, delta: delta)
                    sendPendingUpdate(at: CACurrentMediaTime())
                } else if viewport.zoom > 1 {
                    viewport.pan(by: delta)
                    displayViewport()
                }
                if state == .ended {
                    // Let the display link deliver the final bounded scroll deltas after lift.
                    gestureAnchor = nil
                    lastCentroid = nil
                    scrollsRemote = false
                    isPanning = false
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
            sendPendingUpdate(at: timestamp)
            refreshDisplayLink()
        }

        private func sendPendingUpdate(at timestamp: TimeInterval) {
            if let frame = updates.takeUpdate(at: timestamp) { send(frame) }
            if let sample = directUpdates.takeUpdate(at: timestamp) { send(.trackpad(sample)) }
        }

        private func refreshDisplayLink() {
            guard window != nil, updates.hasPendingUpdate || directUpdates.hasPendingUpdate || predictedCursor != nil else {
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
struct ScreenTwoFingerMotion {
    enum Kind { case pinch, pan, heldPan }

    static let minimumPinchSpread: CGFloat = 6
    private var possiblePinchSince: TimeInterval?

    mutating func classify(travel: CGFloat, spread: CGFloat, at time: TimeInterval) -> Kind? {
        if travel >= 10, travel > spread { return .pan }
        guard spread >= Self.minimumPinchSpread, spread >= travel else {
            possiblePinchSince = nil
            return nil
        }
        // When both fingers spread apart, the midpoint hardly moves. When just
        // one leads, give the other several touch samples to catch up and scroll.
        if travel <= spread * 0.25 { return .pinch }
        let start = possiblePinchSince ?? time
        possiblePinchSince = start
        return time - start >= 0.075 ? .pinch : nil
    }
}

final class ScreenMultiFingerGesture: UIGestureRecognizer {
    private var classifier = ScreenTwoFingerMotion()
    private(set) var motion: ScreenTwoFingerMotion.Kind?
    private(set) var startCentroid = CGPoint.zero
    private(set) var centroid = CGPoint.zero
    private(set) var scale: CGFloat = 1
    var onMultiTouch: (() -> Void)?
    var canHoldToPan: () -> Bool = { false }
    var onTrackpad: ((TrackpadContactFrame) -> Void)?
    var swipeMode: ScreenSwipeMode?
    var hasMultipleTouches: Bool { fingers.count >= 2 || waitingForLift }
    private(set) var isSystemGesture = false
    private(set) var systemAction: ScreenSystemAction?
    private var shortcutOrigins: [UITouch: CGPoint]?
    private var directTouches: [UITouch] = []
    private var systemSwipeCancelled = false

    private var fingers = Set<UITouch>()
    private(set) var waitingForLift = false
    private var startSpan: CGFloat = 0
    private static let holdDuration = Duration.milliseconds(200)
    private static let holdTolerance: CGFloat = 5
    private var holdTask: Task<Void, Never>?
    private var holdOrigins: [UITouch: CGPoint] = [:]

    private func startPanHold() {
        guard startSpan > 0, canHoldToPan() else { return }
        holdOrigins = Dictionary(uniqueKeysWithValues: fingers.map { ($0, $0.location(in: view)) })
        // Stationary fingers may produce no further events. Recognize the hold
        // at the deadline so the user can see when it's safe to start moving.
        let deadline = ContinuousClock.now + Self.holdDuration
        holdTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.holdTask = nil
            self.holdOrigins.removeAll()
            guard self.state == .possible, self.canHoldToPan(), !self.waitingForLift,
                  !self.isSystemGesture, self.fingers.count == 2 else { return }
            // Don't apply any small drift that happened while waiting.
            self.startCentroid = self.centroid
            self.motion = .heldPan
            self.state = .began
        }
    }

    private func cancelPanHold() {
        guard let holdTask else { return }
        holdTask.cancel()
        self.holdTask = nil
        holdOrigins.removeAll()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        fingers.formUnion(touches)
        // Once a third finger joins, suppress pointer/scroll for the rest of this touch sequence.
        if fingers.count >= 3 {
            cancelPanHold()
            isSystemGesture = true
            guard let swipeMode, fingers.count == 3, !waitingForLift, !systemSwipeCancelled, motion == nil else {
                cancelSystemAction()
                onMultiTouch?()
                state = state == .possible ? .failed : .cancelled
                return
            }
            if state == .possible {
                let sum = fingers.reduce(CGPoint.zero) { total, touch in
                    let point = touch.location(in: view)
                    return CGPoint(x: total.x + point.x, y: total.y + point.y)
                }
                startCentroid = CGPoint(x: sum.x / 3, y: sum.y / 3)
                state = .began
            }
            guard state == .began || state == .changed else { return }
            onMultiTouch?()
            switch swipeMode {
            case .direct:
                // Keep this exact order until lift, including when two fingers cross.
                directTouches = Array(fingers)
                reportContacts(.began)
            case .shortcut:
                shortcutOrigins = Dictionary(uniqueKeysWithValues: fingers.map { ($0, $0.location(in: view)) })
            }
            return
        }
        guard !waitingForLift else { return }
        if let pair = measurement {
            startCentroid = pair.center
            centroid = pair.center
            startSpan = pair.span
            onMultiTouch?()
            startPanHold()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if !directTouches.isEmpty { reportContacts(.moved); return }
        guard !isSystemGesture, !waitingForLift, let pair = measurement, startSpan > 0 else { return }
        centroid = pair.center
        scale = pair.span / startSpan
        if state == .possible {
            let travel = hypot(centroid.x - startCentroid.x, centroid.y - startCentroid.y)
            let spread = abs(pair.span - startSpan)
            // A slow scroll or an incipient pinch must not turn into a hold.
            if holdTask != nil, spread >= ScreenTwoFingerMotion.minimumPinchSpread || holdOrigins.contains(where: { touch, origin in
                let point = touch.location(in: view)
                return hypot(point.x - origin.x, point.y - origin.y) > Self.holdTolerance
            }) {
                cancelPanHold()
            }
            guard let decision = classifier.classify(travel: travel, spread: spread, at: event.timestamp) else { return }
            cancelPanHold()
            motion = decision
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
        cancelPanHold()
        if isSystemGesture {
            // Freeze the paired positions on the first lift. Remaining fingers
            // cannot move the result or produce a late pointer, click or scroll.
            if !directTouches.isEmpty {
                reportContacts(.moved)
                finishContacts(.ended)
            } else if !waitingForLift, let origins = shortcutOrigins {
                let directions = origins.map { touch, origin in
                    let end = touch.location(in: view)
                    return ScreenSystemAction.swipe(for: CGPoint(x: end.x - origin.x, y: end.y - origin.y))
                }
                if let first = directions[0], directions.allSatisfy({ $0 == first }) { systemAction = first }
            }
            fingers.subtract(touches)
            waitingForLift = true
            if fingers.isEmpty, state == .began || state == .changed { state = .ended }
            return
        }
        if !waitingForLift, let pair = measurement, startSpan > 0 {
            centroid = pair.center
            scale = pair.span / startSpan
        }
        fingers.subtract(touches)
        // Fingers rarely lift together. Deliver the final paired sample and keep the
        // remaining finger out of the pointer/drag recognizers until it also lifts.
        if !fingers.isEmpty {
            waitingForLift = true
            if state == .began || state == .changed { state = .changed }
            return
        }
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        cancelInteraction()
        state = state == .possible ? .failed : .cancelled
    }

    func cancelInteraction() {
        cancelPanHold()
        if fingers.count >= 2 { waitingForLift = true }
        cancelSystemAction()
    }

    func cancelSystemAction() {
        if !fingers.isEmpty { systemSwipeCancelled = true }
        finishContacts(.cancelled)
        shortcutOrigins = nil
        systemAction = nil
    }

    private func reportContacts(_ phase: TrackpadContactFrame.Phase) {
        guard let bounds = view?.bounds, bounds.width > 0, bounds.height > 0 else {
            cancelSystemAction()
            return
        }
        let contacts = directTouches.enumerated().map { index, finger in
            let point = finger.location(in: view)
            return TrackpadContact(id: UInt8(index),
                                   x: min(1, max(0, (point.x - bounds.minX) / bounds.width)),
                                   y: min(1, max(0, (point.y - bounds.minY) / bounds.height)))
        }
        onTrackpad?(.init(phase: phase, contacts: contacts))
    }

    private func finishContacts(_ phase: TrackpadContactFrame.Phase) {
        guard !directTouches.isEmpty else { return }
        directTouches.removeAll()
        onTrackpad?(.init(phase: phase, contacts: []))
    }

    override func reset() {
        super.reset()
        cancelPanHold()
        finishContacts(.cancelled)
        fingers.removeAll()
        waitingForLift = false
        isSystemGesture = false
        shortcutOrigins = nil
        systemSwipeCancelled = false
        systemAction = nil
        startSpan = 0
        scale = 1
        motion = nil
        classifier = ScreenTwoFingerMotion()
    }
}
