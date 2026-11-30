import XCTest
@testable import JIKA

final class ScreenViewportTests: XCTestCase {
    private let video = CGSize(width: 1920, height: 1080)
    private let bounds = CGRect(x: 12, y: 24, width: 360, height: 240)

    func testFitCentersLetterboxAndRejectsClicksOutsideVideo() {
        let view = ScreenViewport(imageSize: video, bounds: bounds)
        XCTAssertEqual(view.imageFrame, CGRect(x: 12, y: 42.75, width: 360, height: 202.5))
        XCTAssertNil(view.normalized(CGPoint(x: 180, y: 27)))
        XCTAssertEqual(view.normalized(CGPoint(x: bounds.midX, y: bounds.midY)), CGPoint(x: 0.5, y: 0.5))
    }

    func testPinchOnLandscapeVideoInTallPhoneKeepsOffCenterTargetStill() throws {
        let portrait = CGRect(x: 0, y: 0, width: 360, height: 690)
        var view = ScreenViewport(imageSize: video, bounds: portrait)
        let location = CGPoint(x: 210, y: view.imageFrame.minY + 20)
        let target = try XCTUnwrap(view.normalized(location))
        view.magnify(to: 1.8, keeping: target, at: location)
        assertPoint(try XCTUnwrap(view.normalized(location)), target)
        XCTAssertGreaterThanOrEqual(view.imageFrame.minY, portrait.minY)
        XCTAssertLessThanOrEqual(view.imageFrame.maxY, portrait.maxY)
    }

    func testPinchKeepsTheRemoteTargetUnderTheFingersAndTapHitsItAfterPan() throws {
        var view = ScreenViewport(imageSize: video, bounds: bounds)
        let target = try XCTUnwrap(view.normalized(CGPoint(x: 222, y: 118)))
        let fingers = CGPoint(x: 215, y: 129)
        view.magnify(to: 3, keeping: target, at: fingers)
        assertPoint(try XCTUnwrap(view.normalized(fingers)), target)
        view.pan(by: CGPoint(x: 52, y: -18))
        let tapped = CGPoint(x: fingers.x + 52, y: fingers.y - 18)
        assertPoint(try XCTUnwrap(view.normalized(tapped)), target)
        XCTAssertEqual(view.imageFrame.minX + target.x * view.imageFrame.width, tapped.x, accuracy: 0.000001)
        XCTAssertEqual(view.imageFrame.minY + target.y * view.imageFrame.height, tapped.y, accuracy: 0.000001)
    }

    func testPanningReachesEdgesAndPinchingInRestoresTheWholeScreen() throws {
        var view = ScreenViewport(imageSize: video, bounds: bounds)
        let fit = view.imageFrame
        view.magnify(to: 100, keeping: view.center, at: CGPoint(x: bounds.midX, y: bounds.midY))
        XCTAssertEqual(view.zoom, ScreenViewport.maximumZoom)
        view.pan(by: CGPoint(x: 50_000, y: 50_000))
        XCTAssertEqual(view.imageFrame.origin, bounds.origin)
        assertPoint(try XCTUnwrap(view.normalized(bounds.origin)), .zero)
        view.pan(by: CGPoint(x: -50_000, y: -50_000))
        XCTAssertEqual(view.imageFrame.maxX, bounds.maxX, accuracy: 0.000001)
        XCTAssertEqual(view.imageFrame.maxY, bounds.maxY, accuracy: 0.000001)
        XCTAssertNil(view.normalized(CGPoint(x: bounds.minX - 1, y: bounds.midY)))
        view.magnify(to: 0.4, keeping: CGPoint(x: 0.9, y: 0.9), at: bounds.origin)
        XCTAssertEqual(view.zoom, 1)
        XCTAssertEqual(view.imageFrame, fit)
    }

    func testAdaptiveStreamResolutionAndKeyboardResizeKeepTargetAndScale() {
        var view = ScreenViewport(imageSize: video, bounds: bounds)
        view.magnify(to: 4, keeping: CGPoint(x: 0.65, y: 0.35), at: CGPoint(x: bounds.midX, y: bounds.midY))
        let lowerResolution = ScreenViewport(imageSize: CGSize(width: 960, height: 540), bounds: bounds,
                                             zoom: view.zoom, center: view.center)
        XCTAssertEqual(lowerResolution.imageFrame, view.imageFrame)
        let keyboardBounds = CGRect(x: 0, y: 0, width: 360, height: 160)
        let resized = ScreenViewport(imageSize: video, bounds: keyboardBounds, zoom: view.zoom, center: view.center)
        XCTAssertEqual(resized.zoom, 4)
        assertPoint(resized.center, view.center)
    }

    private func assertPoint(_ actual: CGPoint, _ expected: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.x, expected.x, accuracy: 0.000001, file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: 0.000001, file: file, line: line)
    }
}
