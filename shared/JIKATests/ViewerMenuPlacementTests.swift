#if os(iOS)
import SwiftUI
import XCTest
@testable import JIKA

final class ViewerMenuPlacementTests: XCTestCase {
    private let size = CGSize(width: 466, height: 300)
    private let camera = CGRect(x: 400, y: 0, width: 60, height: 56)

    func testDuoUsesRightEdgeAndOnlyMovesWhenTheWholeTargetWouldOverlapTheCamera() {
        let placement = ViewerMenuPlacement(size: size, occlusions: [camera])
        let origin = placement.center(for: .trailing)
        XCTAssertEqual(origin, CGPoint(x: 440, y: 150))
        let underCamera = placement.center(from: origin, offset: CGSize(width: 40, height: -115))
        XCTAssertEqual(underCamera, CGPoint(x: 440, y: 78))
        XCTAssertEqual(underCamera.y - ViewerMenuPlacement.targetSize / 2, camera.maxY)
        let stored = placement.location(for: underCamera)
        XCTAssertEqual(placement.center(for: stored).x, underCamera.x, accuracy: 0.0001)
        XCTAssertEqual(placement.center(for: stored).y, underCamera.y, accuracy: 0.0001)
        let besideCamera = placement.center(from: origin, offset: CGSize(width: -45, height: -110))
        XCTAssertEqual(besideCamera, CGPoint(x: 378, y: 40))
    }

    func testKeyboardResizeAndMirroredCameraUseCurrentLocalCoordinates() {
        let full = ViewerMenuPlacement(size: size, occlusions: [])
        let location = full.location(for: CGPoint(x: 30, y: 125))
        let smaller = ViewerMenuPlacement(size: CGSize(width: size.width, height: 95),
                                          occlusions: [CGRect(x: 6, y: -12, width: 60, height: 46)])
        let center = smaller.center(for: location)
        XCTAssertEqual(center.x, 30, accuracy: 0.0001)
        XCTAssertEqual(center.y, 56)
        XCTAssertEqual(full.center(for: .topTrailing), CGPoint(x: 440, y: 26))
    }

    func testIntersectingOcclusionsPickTheNearestUnblockedCorner() {
        let placement = ViewerMenuPlacement(size: CGSize(width: 220, height: 220),
                                            occlusions: [CGRect(x: 100, y: 0, width: 50, height: 140),
                                                         CGRect(x: 0, y: 100, width: 140, height: 50)])
        let center = placement.center(from: CGPoint(x: 150, y: 150), offset: .zero)
        XCTAssertEqual(center, CGPoint(x: 162, y: 162))
    }

    func testEmptyOcclusionsPreserveDragClampingEvenInSmallContainers() {
        let normal = ViewerMenuPlacement(size: size, occlusions: [.null, .zero])
        XCTAssertEqual(normal.center(from: normal.center(for: .center), offset: CGSize(width: 1000, height: -1000)),
                       CGPoint(x: 440, y: 26))
        let tiny = ViewerMenuPlacement(size: CGSize(width: 20, height: 30), occlusions: [])
        XCTAssertEqual(tiny.center(for: .trailing), CGPoint(x: 10, y: 15))
        XCTAssertEqual(tiny.location(for: CGPoint(x: 10, y: 15)), .center)
    }
}
#endif
