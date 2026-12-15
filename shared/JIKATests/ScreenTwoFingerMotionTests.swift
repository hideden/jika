#if os(iOS)
import UIKit
import XCTest
@testable import JIKA

final class ScreenTwoFingerMotionTests: XCTestCase {
    private final class PositionedTouch: UITouch {
        var point = CGPoint.zero
        override func location(in view: UIView?) -> CGPoint { point }
    }

    func testParallelSwipeCanStartWithOneFingerLeading() {
        var motion = ScreenTwoFingerMotion()
        // The first finger moves 14 points along the line connecting the touches.
        XCTAssertNil(motion.classify(travel: 7, spread: 14, at: 0))
        // Both fingers have now moved in the same direction.
        XCTAssertEqual(motion.classify(travel: 13, spread: 2, at: 0.025), .pan)
    }

    func testPinchWithAStationaryFingerStartsAfterBriefAmbiguity() {
        var motion = ScreenTwoFingerMotion()
        XCTAssertNil(motion.classify(travel: 4, spread: 8, at: 1))
        XCTAssertEqual(motion.classify(travel: 9, spread: 18, at: 1.08), .pinch)
    }

    func testTwoFingersMovingApartRecognizePinchImmediately() {
        var motion = ScreenTwoFingerMotion()
        XCTAssertEqual(motion.classify(travel: 1, spread: 8, at: 0), .pinch)
    }

    func testTwoFingerTapWithJitterLeavesTapRecognizerEligible() {
        var motion = ScreenTwoFingerMotion()
        XCTAssertNil(motion.classify(travel: 2, spread: 3, at: 0))
        XCTAssertNil(motion.classify(travel: 3, spread: 2, at: 0.2))
    }

    @MainActor
    func testTrailingFingerCannotBecomePointerOrMoveScrollCentroid() {
        let first = PositionedTouch()
        let second = PositionedTouch()
        first.point = CGPoint(x: 40, y: 40)
        second.point = CGPoint(x: 80, y: 40)
        let event = UIEvent()
        let gesture = ScreenMultiFingerGesture(target: nil, action: nil)
        gesture.touchesBegan([first, second], with: event)
        first.point.y += 20
        second.point.y += 20
        gesture.touchesMoved([first, second], with: event)
        XCTAssertEqual(gesture.motion, .pan)

        gesture.touchesEnded([first], with: event)
        let lastPairedPoint = gesture.centroid
        second.point.y += 18
        gesture.touchesMoved([second], with: event)
        XCTAssertTrue(gesture.hasMultipleTouches)
        XCTAssertEqual(gesture.centroid, lastPairedPoint)
        gesture.touchesEnded([second], with: event)
        gesture.reset()
        XCTAssertFalse(gesture.hasMultipleTouches)
    }

    @MainActor
    func testDirectSwipePreservesSelectedContactsAndNeverSendsShortcut() throws {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
        let event = UIEvent()
        let gesture = ScreenMultiFingerGesture(target: nil, action: nil)
        view.addGestureRecognizer(gesture)
        gesture.swipeMode = .direct
        var samples = [TrackpadContactFrame]()
        gesture.onTrackpad = { samples.append($0) }
        let fingers = (0..<3).map { index in
            let touch = PositionedTouch()
            touch.point = CGPoint(x: 20 + index * 20, y: 50)
            return touch
        }
        let expectedX = fingers.map { Double($0.point.x / view.bounds.width) }
        gesture.touchesBegan(Set(fingers.dropLast()), with: event)
        XCTAssertTrue(samples.isEmpty)
        gesture.touchesBegan([fingers[2]], with: event)
        XCTAssertEqual(gesture.startCentroid, CGPoint(x: 40, y: 50))
        XCTAssertEqual(samples.map(\.phase), [.began])
        let initial = try XCTUnwrap(samples.first?.contacts)
        XCTAssertEqual(initial.map(\.id), (0..<3).map { UInt8($0) })
        XCTAssertEqual(initial.map(\.x).sorted(), expectedX)
        for touch in fingers { touch.point.x = 160 - touch.point.x }
        gesture.touchesMoved(Set(fingers), with: event)
        let moved = try XCTUnwrap(samples.last)
        XCTAssertEqual(moved.phase, .moved)
        for (before, after) in zip(initial, moved.contacts) {
            XCTAssertEqual(before.id, after.id)
            XCTAssertEqual(after.x, 1 - before.x)
            XCTAssertEqual(after.y, before.y)
        }
        gesture.touchesEnded([fingers[0]], with: event)
        gesture.touchesMoved(Set(fingers.dropFirst()), with: event)
        gesture.touchesEnded(Set(fingers.dropFirst()), with: event)
        XCTAssertEqual(samples.map(\.phase), [.began, .moved, .moved, .ended])
        XCTAssertEqual(samples.last?.contacts, [])
        XCTAssertNil(gesture.systemAction)
    }

    @MainActor
    func testChangingInputGrantOrModeDuringDirectTouchCancelsUntilLift() throws {
        let view = GuestRemoteTouchSurface.TouchView(frame: CGRect(x: 0, y: 0, width: 120, height: 90))
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: view.bounds.size).image { _ in }.cgImage)
        let first = UUID()
        let second = UUID()
        view.update(image: image, controlEnabled: true, inputGrant: first, swipeMode: .direct)
        view.layoutIfNeeded()
        let gesture = try XCTUnwrap(view.gestureRecognizers?.compactMap { $0 as? ScreenMultiFingerGesture }.first)
        var input = [GuestInputFrame]()
        view.send = { input.append($0) }
        let fingers = Set((0..<3).map { _ in PositionedTouch() })
        let event = UIEvent()
        gesture.touchesBegan(fingers, with: event)
        view.update(image: image, controlEnabled: true, inputGrant: second, swipeMode: .direct)
        view.update(image: image, controlEnabled: true, inputGrant: second, swipeMode: .shortcut)
        for finger in fingers { finger.point.x += 50 }
        gesture.touchesMoved(fingers, with: event)
        gesture.touchesEnded(fingers, with: event)
        let phases = input.compactMap { frame -> TrackpadContactFrame.Phase? in
            guard case let .trackpad(sample) = frame else { return nil }
            return sample.phase
        }
        XCTAssertEqual(phases, [.began, .cancelled])
        XCTAssertEqual(input.count, 2)
        XCTAssertNil(gesture.systemAction)
    }

    func testTrackpadSamplesCoalesceAndFlushOnlyFinalPositionOnRelease() {
        let contacts = (0..<4).map { TrackpadContact(id: UInt8($0), x: Double($0) * 0.1, y: 0.4) }
        let began = TrackpadContactFrame(phase: .began, contacts: contacts)
        let ended = TrackpadContactFrame(phase: .ended, contacts: [])
        let cancelled = TrackpadContactFrame(phase: .cancelled, contacts: [])
        func move(_ y: Double) -> TrackpadContactFrame {
            .init(phase: .moved, contacts: contacts.map { .init(id: $0.id, x: $0.x, y: y) })
        }
        var updates = ScreenTrackpadUpdates()
        XCTAssertEqual(updates.accept(began, at: 0), [began])
        XCTAssertTrue(updates.accept(move(0.45), at: 0.01).isEmpty)
        XCTAssertTrue(updates.accept(move(0.5), at: 0.02).isEmpty)
        XCTAssertNil(updates.takeUpdate(at: 0.03))
        XCTAssertEqual(updates.takeUpdate(at: 0.034), move(0.5))
        XCTAssertTrue(updates.accept(move(0.45), at: 0.04).isEmpty)
        XCTAssertEqual(updates.accept(ended, at: 0.041), [move(0.45), ended])
        XCTAssertNil(updates.takeUpdate(at: 1))
        XCTAssertEqual(updates.accept(began, at: 2), [began])
        XCTAssertTrue(updates.accept(move(0.5), at: 2.01).isEmpty)
        XCTAssertEqual(updates.accept(cancelled, at: 2.02), [cancelled])
        XCTAssertTrue(updates.accept(ended, at: 2.03).isEmpty)
    }

    @MainActor
    func testShortcutSwipeUsesReleasePositionAndAllParticipatingFingers() {
        let event = UIEvent()
        func swipe(_ count: Int, _ dx: CGFloat, _ dy: CGFloat, rewind: Bool = false, movingCount: Int? = nil,
                   enabled: Bool = true, revoke: Bool = false) -> ScreenSystemAction? {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 200, height: 160))
            let gesture = ScreenMultiFingerGesture(target: nil, action: nil)
            view.addGestureRecognizer(gesture)
            gesture.swipeMode = enabled ? .shortcut : nil
            let fingers = (0..<count).map { index in
                let finger = PositionedTouch()
                finger.point = CGPoint(x: index * 20, y: 80)
                return finger
            }
            let initial = fingers.map(\.point)
            gesture.touchesBegan(Set(fingers.prefix(2)), with: event)
            gesture.touchesBegan(Set(fingers.dropFirst(2)), with: event)
            for finger in fingers.prefix(movingCount ?? count) {
                finger.point = CGPoint(x: finger.point.x + dx, y: finger.point.y + dy)
            }
            gesture.touchesMoved(Set(fingers), with: event)
            XCTAssertNil(gesture.systemAction)
            if rewind {
                for (finger, start) in zip(fingers, initial) { finger.point = start }
            }
            if revoke { gesture.cancelSystemAction() }
            gesture.touchesEnded([fingers[0]], with: event)
            for finger in fingers.dropFirst() { finger.point.y += 80 }
            gesture.touchesMoved(Set(fingers.dropFirst()), with: event)
            XCTAssertTrue(gesture.hasMultipleTouches)
            gesture.touchesEnded(Set(fingers.dropFirst()), with: event)
            return gesture.systemAction
        }
        XCTAssertEqual(swipe(3, 0, -64), .missionControl)
        XCTAssertEqual(swipe(3, -64, 0), .nextDesktop)
        XCTAssertEqual(swipe(3, 64, 0), .previousDesktop)
        XCTAssertNil(swipe(3, 0, 64))
        XCTAssertNil(swipe(3, 64, -64))
        XCTAssertNil(swipe(3, 12, 0))
        XCTAssertNil(swipe(3, 64, 0, rewind: true))
        XCTAssertNil(swipe(3, 64, 0, movingCount: 2))
        XCTAssertNil(swipe(3, 64, 0, revoke: true))
        XCTAssertNil(swipe(3, 64, 0, enabled: false))
        XCTAssertNil(swipe(4, 64, 0))
    }

    @MainActor
    func testFourthFingerCancelsThreeFingerSwipeUntilAllTouchesLift() {
        let event = UIEvent()
        for direct in [true, false] {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
            let gesture = ScreenMultiFingerGesture(target: nil, action: nil)
            view.addGestureRecognizer(gesture)
            gesture.swipeMode = direct ? .direct : .shortcut
            let fingers = (0..<4).map { _ in PositionedTouch() }
            var phases = [TrackpadContactFrame.Phase]()
            gesture.onTrackpad = { phases.append($0.phase) }
            gesture.touchesBegan(Set(fingers.prefix(3)), with: event)
            for finger in fingers.prefix(3) { finger.point.x += 60 }
            gesture.touchesBegan([fingers[3]], with: event)
            gesture.touchesEnded([fingers[3]], with: event)
            for finger in fingers.prefix(3) { finger.point.y -= 60 }
            gesture.touchesMoved(Set(fingers.prefix(3)), with: event)
            gesture.touchesEnded(Set(fingers.prefix(3)), with: event)
            XCTAssertNil(gesture.systemAction)
            XCTAssertEqual(phases, direct ? [.began, .cancelled] : [])
        }
    }

    @MainActor
    func testAddingAThirdFingerToAnEstablishedScrollDoesNotSendAShortcut() {
        let gesture = ScreenMultiFingerGesture(target: nil, action: nil)
        gesture.swipeMode = .shortcut
        let event = UIEvent()
        let fingers = (0..<3).map { index in
            let finger = PositionedTouch()
            finger.point = CGPoint(x: 20 * index, y: 30)
            return finger
        }
        let pair = Set(fingers.prefix(2))
        gesture.touchesBegan(pair, with: event)
        for finger in pair { finger.point.y += 25 }
        gesture.touchesMoved(pair, with: event)
        XCTAssertEqual(gesture.motion, .pan)
        gesture.touchesBegan([fingers[2]], with: event)
        for finger in fingers { finger.point.x += 60 }
        gesture.touchesEnded(Set(fingers), with: event)
        XCTAssertNil(gesture.systemAction)
    }

    @MainActor
    func testTurningSwipesOffCancelsActiveContactsAndPendingShortcut() throws {
        let event = UIEvent()
        for mode in [ScreenSwipeMode.direct, .shortcut] {
            let view = GuestRemoteTouchSurface.TouchView(frame: CGRect(x: 0, y: 0, width: 160, height: 100))
            let image = try XCTUnwrap(UIGraphicsImageRenderer(size: view.bounds.size).image { _ in }.cgImage)
            view.update(image: image, controlEnabled: true, swipeMode: mode)
            view.layoutIfNeeded()
            let gesture = try XCTUnwrap(view.gestureRecognizers?.compactMap { $0 as? ScreenMultiFingerGesture }.first)
            let fingers = (0..<3).map { _ in PositionedTouch() }
            var phases = [TrackpadContactFrame.Phase]()
            view.send = { if case let .trackpad(frame) = $0 { phases.append(frame.phase) } }
            gesture.touchesBegan(Set(fingers), with: event)
            for finger in fingers { finger.point.x += 60 }
            if mode == .shortcut {
                gesture.touchesEnded([fingers[0]], with: event)
                XCTAssertEqual(gesture.systemAction, .previousDesktop)
            }
            view.update(image: image, controlEnabled: true, swipeMode: nil)
            view.update(image: image, controlEnabled: true, swipeMode: mode)
            let remaining = mode == .shortcut ? Set(fingers.dropFirst()) : Set(fingers)
            gesture.touchesMoved(remaining, with: event)
            gesture.touchesEnded(remaining, with: event)
            XCTAssertNil(gesture.systemAction)
            XCTAssertEqual(phases, mode == .direct ? [.began, .cancelled] : [])
        }
    }

    @MainActor
    func testExtraFingerOrCancelledTouchAbandonsSystemSwipe() {
        for extraFinger in [true, false] {
            let fingers = (0..<3).map { _ in PositionedTouch() }
            let gesture = ScreenMultiFingerGesture(target: nil, action: nil)
            gesture.swipeMode = .shortcut
            let event = UIEvent()
            gesture.touchesBegan(Set(fingers), with: event)
            for finger in fingers { finger.point.x += 80 }
            if extraFinger {
                let fourth = PositionedTouch()
                gesture.touchesBegan([fourth], with: event)
                gesture.touchesEnded([fourth], with: event)
                gesture.touchesEnded(Set(fingers), with: event)
            } else {
                gesture.touchesEnded([fingers[0]], with: event)
                gesture.touchesCancelled(Set(fingers.dropFirst()), with: event)
            }
            XCTAssertNil(gesture.systemAction)
        }
    }

    @MainActor
    func testZoomedHoldSignalsBeforeMovementAndPansUntilFirstLift() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let view = GuestRemoteTouchSurface.TouchView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        controller.view.addSubview(view)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: view.bounds.size).image { _ in }.cgImage)
        view.update(image: image, controlEnabled: true)
        view.layoutIfNeeded()
        let layer = try XCTUnwrap(view.layer.sublayers?.first)
        let gesture = try XCTUnwrap(view.gestureRecognizers?.compactMap { $0 as? ScreenMultiFingerGesture }.first)
        var sent: [GuestInputFrame] = []
        var panning: [Bool] = []
        var beganPanning: ContinuousClock.Instant?
        view.didChangePanning = { active in
            if active { beganPanning = .now }
            panning.append(active)
        }
        view.send = { sent.append($0) }
        XCTAssertFalse(gesture.canHoldToPan())
        let center = CGPoint(x: 100, y: 100)
        for state in [UIGestureRecognizer.State.began, .ended] {
            view.updateTwoFingerGesture(state, motion: .pinch, start: center, centroid: center, scale: 2)
        }
        let zoomed = layer.frame
        let first = PositionedTouch(), second = PositionedTouch()
        first.point = CGPoint(x: 80, y: 100)
        second.point = CGPoint(x: 120, y: 100)
        let event = UIEvent()
        gesture.touchesBegan([first], with: event)
        let bothDown = ContinuousClock.now
        gesture.touchesBegan([second], with: event)
        for finger in [first, second] { finger.point.x += 2 }
        gesture.touchesMoved([first, second], with: event)
        XCTAssertNil(gesture.motion)
        XCTAssertTrue(panning.isEmpty)
        let deadline = ContinuousClock.now + .seconds(1)
        while panning.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(gesture.motion, .heldPan)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(beganPanning) - bothDown, .milliseconds(200))
        XCTAssertEqual(panning, [true])
        XCTAssertEqual(layer.frame, zoomed)

        for finger in [first, second] { finger.point.y += 48 }
        gesture.touchesMoved([first, second], with: event)
        for finger in [first, second] { finger.point.x -= 20 }
        gesture.touchesEnded([first], with: event)
        while panning.last == true, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let atLift = layer.frame
        XCTAssertEqual(atLift.minX - zoomed.minX, -20, accuracy: 0.000001)
        XCTAssertEqual(atLift.minY - zoomed.minY, 48, accuracy: 0.000001)
        XCTAssertEqual(atLift.size, zoomed.size)
        XCTAssertEqual(panning, [true, false])
        second.point.x += 40
        gesture.touchesMoved([second], with: event)
        gesture.touchesEnded([second], with: event)
        XCTAssertEqual(layer.frame, atLift)
        XCTAssertTrue(sent.isEmpty)
    }

    @MainActor
    func testGrantChangeEndsLocalPanAndSuppressesPendingHoldUntilLift() async throws {
        let view = GuestRemoteTouchSurface.TouchView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: view.bounds.size).image { _ in }.cgImage)
        view.update(image: image, controlEnabled: true, inputGrant: UUID())
        view.layoutIfNeeded()
        let gesture = try XCTUnwrap(view.gestureRecognizers?.compactMap { $0 as? ScreenMultiFingerGesture }.first)
        let center = CGPoint(x: 100, y: 100)
        var panning: [Bool] = []
        view.didChangePanning = { panning.append($0) }
        view.send = { _ in XCTFail("A local pan must not send input to either grant") }
        for state in [UIGestureRecognizer.State.began, .ended] {
            view.updateTwoFingerGesture(state, motion: .pinch, start: center, centroid: center, scale: 2)
        }
        let first = PositionedTouch(), second = PositionedTouch()
        first.point = CGPoint(x: 80, y: 100)
        second.point = CGPoint(x: 120, y: 100)
        let event = UIEvent()
        gesture.touchesBegan([first, second], with: event)
        view.update(image: image, controlEnabled: true, inputGrant: UUID())
        try await Task.sleep(for: .milliseconds(270))
        for finger in [first, second] { finger.point.y += 30 }
        gesture.touchesMoved([first, second], with: event)
        XCTAssertNil(gesture.motion)
        XCTAssertTrue(panning.isEmpty)
        gesture.touchesEnded([first, second], with: event)
        gesture.reset()

        view.updateTwoFingerGesture(.began, motion: .heldPan, start: center, centroid: center, scale: 1)
        view.update(image: image, controlEnabled: false)
        XCTAssertEqual(panning, [true, false])
        XCTAssertFalse(gesture.canHoldToPan())
    }

    @MainActor
    func testEarlyMovementPreservesScrollAndPinchEvenAfterAPause() async throws {
        let event = UIEvent()
        let swipe = ScreenMultiFingerGesture(target: nil, action: nil)
        let pinch = ScreenMultiFingerGesture(target: nil, action: nil)
        swipe.canHoldToPan = { true }
        pinch.canHoldToPan = { true }
        let first = PositionedTouch(), second = PositionedTouch()
        first.point = CGPoint(x: 60, y: 60)
        second.point = CGPoint(x: 100, y: 60)
        swipe.touchesBegan([first, second], with: event)
        // More than finger jitter, but less than the 10-point swipe threshold.
        for finger in [first, second] { finger.point.x += 7 }
        swipe.touchesMoved([first, second], with: event)
        let a = PositionedTouch(), b = PositionedTouch()
        a.point = CGPoint(x: 60, y: 80)
        b.point = CGPoint(x: 100, y: 80)
        pinch.touchesBegan([a, b], with: event)
        a.point.x += 4
        b.point.x -= 4
        pinch.touchesMoved([a, b], with: event)
        XCTAssertEqual(pinch.motion, .pinch)
        try await Task.sleep(for: .milliseconds(270))
        XCTAssertNil(swipe.motion)
        XCTAssertEqual(pinch.motion, .pinch)
        XCTAssertEqual(pinch.scale, 0.8, accuracy: 0.000001)
        for finger in [first, second] { finger.point.x += 7 }
        swipe.touchesMoved([first, second], with: event)
        XCTAssertEqual(swipe.motion, .pan)
    }

    @MainActor
    func testHoldDoesNotSurviveFirstLiftThirdFingerOrCancellation() async throws {
        let event = UIEvent()
        let gestures = (0..<4).map { _ in ScreenMultiFingerGesture(target: nil, action: nil) }
        let first = PositionedTouch(), second = PositionedTouch()
        first.point = CGPoint(x: 60, y: 60)
        second.point = CGPoint(x: 100, y: 60)
        for gesture in gestures {
            gesture.canHoldToPan = { true }
            gesture.touchesBegan([first, second], with: event)
        }
        gestures[0].touchesEnded([first], with: event)
        gestures[1].swipeMode = .shortcut
        gestures[1].touchesBegan([PositionedTouch()], with: event)
        gestures[2].touchesCancelled([first, second], with: event)
        gestures[3].cancelInteraction()
        try await Task.sleep(for: .milliseconds(270))
        for gesture in gestures { XCTAssertNil(gesture.motion) }
        XCTAssertTrue(gestures[1].isSystemGesture)
        XCTAssertTrue(gestures[0].waitingForLift)
        gestures[0].touchesEnded([second], with: event)
        // UIKit may immediately reset a failed recognizer to .possible.
        XCTAssertTrue([.failed, .possible].contains(gestures[0].state))
    }

    @MainActor
    func testParallelSwipeScrollsTheMacAtFitAndZoomAndPansInViewOnly() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let view = GuestRemoteTouchSurface.TouchView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        controller.view.addSubview(view)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: view.bounds.size).image { _ in }.cgImage)
        let pointer = CGPoint(x: 0.75, y: 0.25)
        view.update(image: image, controlEnabled: true, cursorMode: .local, remoteCursor: pointer)
        view.layoutIfNeeded()
        let layer = try XCTUnwrap(view.layer.sublayers?.first)
        let cursorLayer = try XCTUnwrap(layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        let center = CGPoint(x: 100, y: 100)
        func gesture(_ motion: ScreenTwoFingerMotion.Kind, end: CGPoint, scale: CGFloat = 1) {
            view.updateTwoFingerGesture(.began, motion: motion, start: center, centroid: end, scale: scale)
            view.updateTwoFingerGesture(.ended, motion: motion, start: center, centroid: end, scale: scale)
        }
        var sent: [GuestInputFrame] = []
        var zoomChanges: [CGFloat] = []
        var panning: [Bool] = []
        view.didChangePanning = { panning.append($0) }
        view.send = { sent.append($0) }
        view.didChangeZoom = { zoomChanges.append($0) }
        for zoom: CGFloat in [1, 2] {
            if zoom > 1 { gesture(.pinch, end: center, scale: zoom) }
            let frame = layer.frame
            let originalCursor = cursorLayer.position
            XCTAssertEqual(frame.width, 200 * zoom)
            for end in [CGPoint(x: 76, y: 100), CGPoint(x: 100, y: 132), CGPoint(x: 124, y: 68)] {
                gesture(.pan, end: end)
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while sent.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(sent, [.scroll(x: 0.75, y: 0.25, deltaX: end.x - center.x, deltaY: end.y - center.y)])
                XCTAssertEqual(layer.frame, frame)
                XCTAssertEqual(cursorLayer.position, originalCursor)
                sent.removeAll()
            }
        }
        XCTAssertTrue(panning.isEmpty)

        let smallerImage = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { _ in }.cgImage)
        view.update(image: smallerImage, controlEnabled: false)
        XCTAssertEqual(layer.frame.width, 400)
        let zoomed = layer.frame
        gesture(.pan, end: CGPoint(x: 124, y: 68))
        XCTAssertEqual(panning, [true, false])
        XCTAssertEqual(layer.frame.minX - zoomed.minX, 24, accuracy: 0.000001)
        XCTAssertEqual(layer.frame.minY - zoomed.minY, -32, accuracy: 0.000001)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(zoomChanges, [2])
    }
}
#endif
