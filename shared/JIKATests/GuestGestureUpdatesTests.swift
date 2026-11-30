import XCTest
@testable import JIKA

final class GuestGestureUpdatesTests: XCTestCase {
    private let start: TimeInterval = 1_234_567.875

    func testFastPointerSamplesUseNewestPositionAndFlushOnLift() {
        var updates = GuestGestureUpdates()
        var sentTicks: [Int] = []
        for tick in 1...120 {
            let x = Double(tick) / 120
            updates.movePointer(to: CGPoint(x: x, y: 0.5))
            if let frame = updates.takeUpdate(at: start + Double(tick) / 120) {
                sentTicks.append(tick)
                XCTAssertEqual(frame, .movePointer(x: x, y: 0.5))
            }
        }
        XCTAssertEqual(sentTicks, Array(stride(from: 1, through: 119, by: 2)))
        XCTAssertEqual(updates.takePointerUpdate(), .movePointer(x: 1, y: 0.5))
        XCTAssertFalse(updates.hasPendingUpdate)
    }

    func testPointerAndWheelBothAdvanceWhenMouseMovesWhileScrolling() {
        var updates = GuestGestureUpdates()
        for tick in 0..<12 {
            let p = CGPoint(x: Double(tick) / 12, y: 0.5)
            updates.movePointer(to: p)
            updates.accumulateScroll(at: p, delta: CGPoint(x: 0, y: 1))
            let expected: GuestInputFrame = tick.isMultiple(of: 2) ? .movePointer(x: p.x, y: p.y)
                : .scroll(x: p.x, y: p.y, deltaX: 0, deltaY: 2)
            XCTAssertEqual(updates.takeUpdate(at: start + Double(tick) / 60), expected)
        }
        XCTAssertEqual(updates.beginDrag(at: .zero), .beginDrag(x: 0, y: 0))
        XCTAssertNil(updates.takePointerUpdate())
    }

    func testContinuouslyMovingDragPublishesOnEvery60HzRefresh() {
        var updates = GuestGestureUpdates()
        XCTAssertEqual(updates.beginDrag(at: .zero), .beginDrag(x: 0, y: 0))
        var sent = [GuestInputFrame]()
        let expected = (1...600).map { tick in GuestInputFrame.moveDrag(x: Double(tick) / 600, y: 0.5) }
        for tick in 1...600 {
            updates.moveDrag(to: CGPoint(x: Double(tick) / 600, y: 0.5))
            if let frame = updates.takeUpdate(at: start + Double(tick) / 60) { sent.append(frame) }
        }
        XCTAssertEqual(sent.count, 600)
        XCTAssertTrue(sent == expected, "Every 60 Hz tick should send that tick's position")
    }

    func test120HzSamplingSendsTheLatestPointOnAlternateTicks() {
        var updates = GuestGestureUpdates()
        _ = updates.beginDrag(at: .zero)
        var sentTicks = [Int]()
        for tick in 1...120 {
            let x = Double(tick) / 120
            updates.moveDrag(to: CGPoint(x: x, y: 0.5))
            if let frame = updates.takeUpdate(at: start + Double(tick) / 120) {
                XCTAssertEqual(frame, .moveDrag(x: x, y: 0.5))
                sentTicks.append(tick)
            }
        }
        XCTAssertEqual(sentTicks, Array(stride(from: 1, through: 119, by: 2)))
    }

    func testPausedFramesResumeAtLatestPointWithoutCatchUpBurst() {
        var updates = GuestGestureUpdates()
        _ = updates.beginDrag(at: .zero)
        updates.moveDrag(to: CGPoint(x: 0.1, y: 0.5))
        XCTAssertEqual(updates.takeUpdate(at: start), .moveDrag(x: 0.1, y: 0.5))
        updates.moveDrag(to: CGPoint(x: 0.2, y: 0.5))
        updates.moveDrag(to: CGPoint(x: 0.4, y: 0.5))
        let resumed = start + 0.31
        XCTAssertEqual(updates.takeUpdate(at: resumed), .moveDrag(x: 0.4, y: 0.5))
        updates.moveDrag(to: CGPoint(x: 0.7, y: 0.5))
        XCTAssertNil(updates.takeUpdate(at: resumed))
        XCTAssertNil(updates.takeUpdate(at: resumed + 1.0 / 120))
        XCTAssertEqual(updates.takeUpdate(at: resumed + 1.0 / 60), .moveDrag(x: 0.7, y: 0.5))
    }

    func testStationaryDragStaysActiveAndReleaseFlushesTheExactFinalPoint() {
        var updates = GuestGestureUpdates()
        XCTAssertFalse(updates.isDragging)
        _ = updates.beginDrag(at: .zero)
        XCTAssertTrue(updates.isDragging)
        XCTAssertNil(updates.takeUpdate(at: start))
        updates.moveDrag(to: CGPoint(x: 0.25, y: 0.5))
        XCTAssertEqual(updates.takeUpdate(at: start + 1), .moveDrag(x: 0.25, y: 0.5))
        XCTAssertFalse(updates.hasPendingUpdate)
        XCTAssertTrue(updates.isDragging)
        XCTAssertNil(updates.takeUpdate(at: start + 2))
        updates.moveDrag(to: CGPoint(x: 0.625, y: 0.75))
        XCTAssertEqual(updates.finishDrag(), [.moveDrag(x: 0.625, y: 0.75), .endDrag(x: 0.625, y: 0.75)])
        XCTAssertFalse(updates.isDragging)
        XCTAssertNil(updates.takeUpdate(at: start + 3))
        XCTAssertTrue(updates.finishDrag().isEmpty)
    }
}
