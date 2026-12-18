import XCTest
@testable import JIKA

final class GuestVideoAdaptationTests: XCTestCase {
    private func profile(_ quality: GuestVideoQuality, _ fps: Double) -> GuestVideoProfile {
        GuestVideoProfile(quality: quality, framesPerSecond: fps)
    }

    private func applyPressure(_ adaptation: inout GuestVideoAdaptation, at start: TimeInterval) -> [GuestVideoProfile] {
        [0.0, 0.25, 0.55].compactMap { adaptation.recordDelivery(.congested, at: start + $0) }
    }

    func testSustainedCongestionSacrificesCadenceBeforeResolutionAndStopsAtFloor() {
        var adaptation = GuestVideoAdaptation()
        XCTAssertEqual(adaptation.profile, profile(.high, 60))
        let expected = [profile(.high, 30), profile(.high, 20), profile(.high, 15), profile(.high, 10),
                        profile(.medium, 10), profile(.low, 10)]
        for (index, next) in expected.enumerated() {
            XCTAssertEqual(applyPressure(&adaptation, at: Double(index) * 2), [next])
            XCTAssertEqual(adaptation.profile, next)
        }
        XCTAssertTrue(applyPressure(&adaptation, at: 12).isEmpty)
        XCTAssertEqual(adaptation.profile, profile(.low, 10))
    }

    func testEachSelectedFloorIsReachedBeforeReducingResolution() {
        let range = ScreenQualityPreferences.minimumFPSRange
        for floor in stride(from: range.lowerBound, through: range.upperBound, by: ScreenQualityPreferences.minimumFPSStep) {
            var adaptation = GuestVideoAdaptation(preference: .init(minimumFPS: floor))
            var levels = [adaptation.profile]
            for index in 0..<11 { levels += applyPressure(&adaptation, at: Double(index) * 2) }
            XCTAssertEqual(levels.first, profile(.high, 60))
            XCTAssertEqual(levels.suffix(3), [profile(.high, floor), profile(.medium, floor), profile(.low, floor)])
            XCTAssertTrue(levels.allSatisfy { $0.framesPerSecond >= floor })
        }
    }

    func testHalfFPSPressureAndRecoveryFollowFrameDeliveryIntervals() {
        var adaptation = GuestVideoAdaptation(preference: .init(minimumFPS: 0.5))
        for index in 0..<8 { _ = applyPressure(&adaptation, at: Double(index) * 2) }
        XCTAssertEqual(adaptation.profile, profile(.high, 0.5))
        let pressure = [17.0, 19.1, 21.2].compactMap { adaptation.recordDelivery(.congested, at: $0) }
        XCTAssertEqual(pressure, [profile(.medium, 0.5)])

        var queue = GuestVideoQueuePressure(window: adaptation.profile.pressureWindow)
        for time in [23.0, 25.1, 27.2] { queue.recordDrop(at: time) }
        XCTAssertEqual(queue.consume(at: 29.3), .sustained)
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 29.3, queuePressure: .sustained), profile(.low, 0.5))
        XCTAssertNil(adaptation.recordDelivery(.delivered, at: 32))
        XCTAssertNil(adaptation.recordDelivery(.delivered, at: 45), "Idle time is not recovery")
        let recovered = (1...28).compactMap { adaptation.recordDelivery(.delivered, at: 45 + 2 * Double($0)) }
        XCTAssertEqual(recovered.prefix(3), [profile(.medium, 0.5), profile(.high, 0.5), profile(.high, 1)])
        XCTAssertEqual(recovered.count, 3, "At 1 fps, one delivery every two seconds is too sparse to upgrade again")
    }

    func testChangingOnlyTheFloorPreservesDetailAndRecoversFromFiveFPS() {
        var adaptation = GuestVideoAdaptation()
        for index in 0..<5 { _ = applyPressure(&adaptation, at: Double(index) * 2) }
        XCTAssertEqual(adaptation.profile, profile(.medium, 10))
        adaptation.setPreference(.init(minimumFPS: 25))
        XCTAssertEqual(adaptation.profile, profile(.medium, 25))
        adaptation.setPreference(.init(minimumFPS: 5))
        XCTAssertEqual(adaptation.profile, profile(.medium, 5))
        let recovered = (0...25).compactMap { adaptation.recordDelivery(.delivered, at: 10 + Double($0) / 5) }
        XCTAssertEqual(recovered, [profile(.high, 5)])
        adaptation.setPreference(.init(minimumFPS: 20))
        XCTAssertEqual(adaptation.profile, profile(.high, 20))
        adaptation.setPreference(.init(minimumFPS: 25))
        XCTAssertEqual(adaptation.profile, profile(.high, 25))
        adaptation.setPreference(.init(minimumFPS: 5))
        XCTAssertEqual(adaptation.profile, profile(.high, 20))
    }

    func testResolutionRecoversInThreeSecondStepsBeforeIncreasingFPS() {
        var adaptation = GuestVideoAdaptation()
        for index in 0..<6 { _ = applyPressure(&adaptation, at: Double(index) * 2) }
        let changes = (0...95).compactMap { index -> Int? in
            adaptation.recordDelivery(.delivered, at: 12 + Double(index) / 10) == nil ? nil : index
        }
        XCTAssertEqual(changes, [30, 61, 92])
        XCTAssertEqual(adaptation.profile, profile(.high, 15))
    }

    func testFailedResolutionUpgradeWaitsForLongerStabilityBeforeRetry() {
        var adaptation = GuestVideoAdaptation()
        for index in 0..<5 { _ = applyPressure(&adaptation, at: Double(index) * 2) }
        for index in 0..<30 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: 10 + Double(index) / 10))
        }
        XCTAssertNil(adaptation.recordDelivery(.delivered, at: 13, queuePressure: .overflow))
        for index in 0..<30 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: 14 + Double(index) / 10))
        }
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 17), profile(.high, 10))
        XCTAssertEqual(applyPressure(&adaptation, at: 18), [profile(.medium, 10)])
        for index in 0..<120 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: 19 + Double(index) / 10))
        }
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 31), profile(.high, 10))
    }

    func testRecoveryRestoresResolutionBeforeCadenceOneLevelAtATime() {
        var adaptation = GuestVideoAdaptation()
        for index in 0..<6 { _ = applyPressure(&adaptation, at: Double(index) * 2) }
        let recovered = (0...820).compactMap {
            adaptation.recordDelivery(.delivered, at: 12 + Double($0) / 10)
        }
        XCTAssertEqual(recovered, [profile(.medium, 10), profile(.high, 10), profile(.high, 15),
                                   profile(.high, 20), profile(.high, 30), profile(.high, 60)])
        XCTAssertEqual(adaptation.profile, profile(.high, 60))
    }

    func testPreferenceChangesResetTheProfileAndBoundFutureRecovery() {
        var adaptation = GuestVideoAdaptation()
        _ = applyPressure(&adaptation, at: 0)
        adaptation.setPreference(.init(quality: .high))
        XCTAssertEqual(adaptation.profile, profile(.high, 30))

        for ceiling in [GuestVideoQuality.medium, .low] {
            adaptation.setPreference(.init(quality: ceiling))
            XCTAssertEqual(adaptation.profile, profile(ceiling, 60))
            var reduced: [GuestVideoProfile] = []
            for i in 0..<6 { reduced += applyPressure(&adaptation, at: Double(i) * 2) }
            var expected = [profile(ceiling, 30), profile(ceiling, 20), profile(ceiling, 15), profile(ceiling, 10)]
            if ceiling == .medium { expected.append(profile(.low, 10)) }
            XCTAssertEqual(reduced, expected)
            let recovered = (0...650).compactMap {
                adaptation.recordDelivery(.delivered, at: 15 + Double($0) / 10)
            }
            XCTAssertEqual(recovered, Array(([profile(ceiling, 60)] + expected.dropLast()).reversed()))
            XCTAssertEqual(adaptation.profile, profile(ceiling, 60))
        }

        adaptation.setPreference(.init(quality: .high))
        XCTAssertEqual(adaptation.profile, profile(.high, 60))
    }

    func testBriefCongestionAndWaitingForKeyframeKeepInitialQuality() {
        var adaptation = GuestVideoAdaptation()
        for index in 0..<60 {
            XCTAssertNil(adaptation.recordDelivery(.waitingForKeyframe, at: Double(index) / 20))
        }
        for time in [3, 3.05, 3.11] {
            XCTAssertNil(adaptation.recordDelivery(.congested, at: time))
        }
        XCTAssertNil(adaptation.recordDelivery(.delivered, at: 3.2))
        XCTAssertEqual(adaptation.profile, profile(.high, 60))

        XCTAssertEqual(adaptation.recordDelivery(.congested, at: 3.5), profile(.high, 30))
        XCTAssertNil(adaptation.recordDelivery(.waitingForKeyframe, at: 3.6))
        XCTAssertEqual(adaptation.profile, profile(.high, 30))
    }

    func testPressureExpiresAndCannotDowngradeAgainDuringCooldown() {
        var adaptation = GuestVideoAdaptation()
        for time in [0, 2.5, 5, 5.25] {
            XCTAssertNil(adaptation.recordDelivery(.congested, at: time))
        }
        XCTAssertEqual(adaptation.recordDelivery(.congested, at: 5.51), profile(.high, 30))
        for time in [5.6, 5.85, 6.13] {
            XCTAssertNil(adaptation.recordDelivery(.congested, at: time))
        }
        XCTAssertEqual(adaptation.recordDelivery(.congested, at: 7.02), profile(.high, 20))
    }

    func testSlowCompletedSendsAccountForEvictionsInBetween() {
        var adaptation = GuestVideoAdaptation()
        var pressure = GuestVideoQueuePressure()
        for time in [0.15, 0.4, 0.7, 1.2] { pressure.recordDrop(at: time) }
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 1.4, queuePressure: pressure.consume(at: 1.4)), profile(.high, 30))
        XCTAssertEqual(pressure.consume(at: 1.41), .none)

        // Each following WebKit send completes after 1.2s, with one fresh eviction.
        for time in [2.5, 3.7] {
            pressure.recordDrop(at: time)
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: time, queuePressure: pressure.consume(at: time)))
        }
        pressure.recordDrop(at: 4.9)
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 4.9, queuePressure: pressure.consume(at: 4.9)), profile(.high, 20))
    }

    func testStaleQueueEvictionsAndIsolatedDropsDoNotDowngrade() {
        var adaptation = GuestVideoAdaptation()
        var pressure = GuestVideoQueuePressure()
        for time in [0.05, 0.3, 0.8] { pressure.recordDrop(at: time) }
        XCTAssertEqual(pressure.consume(at: 4), .none)
        for time in [4.25, 6.05, 7.85, 9.65] {
            pressure.recordDrop(at: time)
            let feedback = pressure.consume(at: time)
            XCTAssertEqual(feedback, .overflow)
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: time, queuePressure: feedback))
            let clear = pressure.consume(at: time + 0.1)
            XCTAssertEqual(clear, .none)
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: time + 0.1, queuePressure: clear))
        }
        XCTAssertEqual(adaptation.profile, profile(.high, 60))
    }

    func testIdleAndSparseDeliveryCannotPromoteQuality() {
        var adaptation = GuestVideoAdaptation()
        _ = applyPressure(&adaptation, at: 0)
        XCTAssertNil(adaptation.recordDelivery(.delivered, at: 1))
        XCTAssertNil(adaptation.recordDelivery(.waitingForKeyframe, at: 60))
        for index in 0...100 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: 100 + Double(index) / 2))
        }
        XCTAssertEqual(adaptation.profile, profile(.high, 30))
    }

    func testFrameRateRecoversEveryThreeSecondsAndBacksOffAfterRelapse() {
        var adaptation = GuestVideoAdaptation()
        for index in 0..<4 { _ = applyPressure(&adaptation, at: Double(index) * 2) }
        XCTAssertEqual(adaptation.profile, profile(.high, 10))
        let changes = (0...127).compactMap { index -> Int? in
            adaptation.recordDelivery(.delivered, at: 8 + Double(index) / 10) == nil ? nil : index
        }
        XCTAssertEqual(changes.count, 4)
        var firstSample = 0
        for change in changes {
            // Decimal timestamps can fall just short of three seconds on the boundary.
            XCTAssertTrue((30...31).contains(change - firstSample))
            firstSample = change + 1
        }
        XCTAssertEqual(adaptation.profile, profile(.high, 60))
        XCTAssertEqual(applyPressure(&adaptation, at: 22), [profile(.high, 30)])
        for index in 0..<120 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: 23 + Double(index) / 10))
        }
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 35), profile(.high, 60))
    }

    func testCongestionRestartsTheRecoveryWindow() {
        var adaptation = GuestVideoAdaptation()
        _ = applyPressure(&adaptation, at: 0)
        for index in 10..<40 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: Double(index) / 10))
        }
        XCTAssertNil(adaptation.recordDelivery(.congested, at: 3.95))
        for index in 40..<70 {
            XCTAssertNil(adaptation.recordDelivery(.delivered, at: Double(index) / 10))
        }
        XCTAssertEqual(adaptation.recordDelivery(.delivered, at: 7), profile(.high, 60))
    }
}
