#if os(iOS)
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class ScreenCursorOverlayTests: XCTestCase {
    func testPredictionIgnoresAnOlderSampleThenReconcilesToTheMac() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let view = GuestRemoteTouchSurface.TouchView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        controller.view.addSubview(view)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 50)).image { _ in }.cgImage!
        let actual = CGPoint(x: 0.25, y: 0.4)
        let touch = CGPoint(x: 0.7, y: 0.6)
        view.update(image: image, controlEnabled: true, cursorMode: .local, remoteCursor: actual)
        view.layoutIfNeeded()
        let imageLayer = try XCTUnwrap(view.layer.sublayers?.first)
        let arrow = try XCTUnwrap(imageLayer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertEqual(imageLayer.frame, CGRect(x: 0, y: 50, width: 200, height: 100))
        XCTAssertFalse(arrow.isHidden)
        XCTAssertEqual(arrow.position, CGPoint(x: 50, y: 40))

        var sent: [GuestInputFrame] = []
        view.send = { sent.append($0) }
        let move = GuestInputFrame.movePointer(x: touch.x, y: touch.y)
        view.sendPointer(move, at: touch)
        XCTAssertEqual(sent, [move])
        XCTAssertEqual(arrow.position, CGPoint(x: 140, y: 60))
        view.update(image: image, controlEnabled: true, cursorMode: .local, remoteCursor: actual)
        XCTAssertEqual(arrow.position, CGPoint(x: 140, y: 60))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while arrow.position != CGPoint(x: 50, y: 40), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(arrow.position, CGPoint(x: 50, y: 40))
        view.update(image: image, controlEnabled: true, cursorMode: .embedded, remoteCursor: actual)
        XCTAssertTrue(arrow.isHidden)
        view.update(image: image, controlEnabled: false, cursorMode: .local, remoteCursor: actual)
        view.sendPointer(move, at: touch)
        XCTAssertFalse(arrow.isHidden)
        XCTAssertEqual(arrow.position, CGPoint(x: 50, y: 40))
        XCTAssertEqual(sent, [move])
        view.update(image: image, controlEnabled: false, cursorMode: .local, remoteCursor: nil)
        XCTAssertTrue(arrow.isHidden)
    }
}
#endif
