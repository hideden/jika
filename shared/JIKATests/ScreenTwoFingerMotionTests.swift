#if os(iOS)
import UIKit
import XCTest
@testable import JIKA

final class ScreenTwoFingerMotionTests: XCTestCase {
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
        final class PositionedTouch: UITouch {
            var point = CGPoint.zero
            override func location(in view: UIView?) -> CGPoint { point }
        }
        let first = PositionedTouch()
        let second = PositionedTouch()
        first.point = CGPoint(x: 40, y: 40)
        second.point = CGPoint(x: 80, y: 40)
        let event = UIEvent()
        let gesture = ScreenTwoFingerGesture(target: nil, action: nil)
        gesture.touchesBegan([first, second], with: event)
        first.point.y += 20
        second.point.y += 20
        gesture.touchesMoved([first, second], with: event)
        XCTAssertEqual(gesture.motion, .pan)

        gesture.touchesEnded([first], with: event)
        let lastPairedPoint = gesture.centroid
        second.point.y += 18
        gesture.touchesMoved([second], with: event)
        XCTAssertTrue(gesture.hasTwoTouches)
        XCTAssertEqual(gesture.centroid, lastPairedPoint)
        gesture.touchesEnded([second], with: event)
        gesture.reset()
        XCTAssertFalse(gesture.hasTwoTouches)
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
        let end = CGPoint(x: 124, y: 68)
        func gesture(pinching: Bool, end: CGPoint, scale: CGFloat = 1) {
            view.updateTwoFingerGesture(.began, pinching: pinching, start: center, centroid: end, scale: scale)
            view.updateTwoFingerGesture(.ended, pinching: pinching, start: center, centroid: end, scale: scale)
        }
        var sent: [GuestInputFrame] = []
        var zoomChanges: [CGFloat] = []
        view.send = { sent.append($0) }
        view.didChangeZoom = { zoomChanges.append($0) }
        for zoom: CGFloat in [1, 2] {
            if zoom > 1 { gesture(pinching: true, end: center, scale: zoom) }
            let frame = layer.frame
            let originalCursor = cursorLayer.position
            XCTAssertEqual(frame.width, 200 * zoom)
            gesture(pinching: false, end: end)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while sent.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(sent, [.scroll(x: 0.75, y: 0.25, deltaX: 24, deltaY: -32)])
            XCTAssertEqual(layer.frame, frame)
            XCTAssertEqual(cursorLayer.position, originalCursor)
            sent.removeAll()
        }

        let smallerImage = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { _ in }.cgImage)
        view.update(image: smallerImage, controlEnabled: false)
        XCTAssertEqual(layer.frame.width, 400)
        let zoomed = layer.frame
        gesture(pinching: false, end: end)
        XCTAssertEqual(layer.frame.minX - zoomed.minX, 24, accuracy: 0.000001)
        XCTAssertEqual(layer.frame.minY - zoomed.minY, -32, accuracy: 0.000001)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(zoomChanges, [2])
    }
}
#endif
