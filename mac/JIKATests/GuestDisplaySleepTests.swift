import AppKit
import CoreMedia
import CoreMediaIO.CMIOSampleBuffer
import CoreVideo
import IOKit.pwr_mgt
import os
import XCTest
@testable import JIKA

@MainActor
final class GuestDisplaySleepTests: XCTestCase {
    func testCursorDiagnosticsRecordOnlyKnownEmbeddedVisibilityChanges() throws {
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 32)
        let pixels = try GuestVideoTestSource.makeBuffer(width: 64, height: 32, index: 0)
        let format = try CMVideoFormatDescription(imageBuffer: pixels)
        let sample = try CMSampleBuffer(imageBuffer: pixels, formatDescription: format,
            sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
        let key = try XCTUnwrap(kCMIOSampleBufferAttachmentKey_MouseAndKeyboardModifiers?.takeUnretainedValue())
        let cursorKey = try XCTUnwrap(kCMIOSampleBufferAttachment_MouseAndKeyboardModifiersKey_CursorIsVisible?.takeUnretainedValue()) as String
        let initialID = DebugLogStore.shared.entries.last?.id ?? 0
        for embedded in [false, true] {
            let recorder = DisplayRecorder(displayID: 1, expectedBounds: bounds, capturesCursor: embedded,
                                          sessionQueue: DispatchQueue(label: "capture.test"), onStop: { _ in })
            // Identical pixels can accompany changing or missing cursor metadata.
            for visible: Any? in [nil, true, true, nil, NSNumber(value: Int32(0)), true, false, false, true] {
                if let visible {
                    let fields = [cursorKey: visible]
                    CMSetAttachment(sample, key: key, value: fields as CFDictionary, attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
                } else {
                    CMRemoveAttachment(sample, key: key)
                }
                recorder.receive(sample)
            }
            let events = DebugLogStore.shared.entries.filter { $0.id > initialID }.compactMap { entry in
                entry.line.split(separator: " ").last.map(String.init)
            }.filter { $0.hasPrefix("host.capture.cursor.") }
            XCTAssertEqual(events, embedded ? ["host.capture.cursor.visible", "host.capture.cursor.hidden", "host.capture.cursor.visible"] : [])
        }
    }

    func testCaptureDeliversPixelChangesAndSkipsIdenticalImagesWithDifferentStrides() throws {
        func buffer(width: Int = 7, alignment: Int, padding: Int32, lastPixel: UInt32 = 0xff00_0000) throws -> CVPixelBuffer {
            let height = 3
            let attributes = [kCVPixelBufferBytesPerRowAlignmentKey: alignment] as CFDictionary
            var created: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &created), kCVReturnSuccess)
            let pixels = try XCTUnwrap(created)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            memset(base, padding, height * stride)
            for row in 0..<height {
                let line = (base + row * stride).assumingMemoryBound(to: UInt32.self)
                for column in 0..<width { line[column] = 0xff00_0000 }
                if row == height - 1 { line[width - 1] = lastPixel }
            }
            return pixels
        }
        let first = try buffer(alignment: 32, padding: 0)
        let duplicate = try buffer(alignment: 256, padding: 123)
        XCTAssertNotEqual(CVPixelBufferGetBytesPerRow(first), CVPixelBufferGetBytesPerRow(duplicate))
        let changed = try buffer(alignment: 256, padding: 123, lastPixel: 0xff00_0001)

        var changes = DisplayRecorder.FrameChanges()
        XCTAssertTrue(changes.shouldDeliver(first))
        XCTAssertFalse(changes.shouldDeliver(duplicate))
        XCTAssertTrue(changes.shouldDeliver(changed))
        XCTAssertFalse(changes.shouldDeliver(changed))
        XCTAssertTrue(changes.shouldDeliver(duplicate))
        XCTAssertTrue(try changes.shouldDeliver(buffer(width: 8, alignment: 256, padding: 123)))
        var resumed = DisplayRecorder.FrameChanges()
        XCTAssertTrue(resumed.shouldDeliver(duplicate))
    }

    func testRunningModePublishesAndReleasesAnIdleDisplayAssertionInMacOS() async throws {
        let suite = "JIKA.DisplayAwakeSystem." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func holdsDisplayAssertion() -> Bool {
            var byProcess: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
                  let assertions = byProcess?.takeRetainedValue() as NSDictionary?,
                  let ours = assertions[NSNumber(value: getpid())] as? [[String: Any]] else { return false }
            return ours.contains {
                $0[kIOPMAssertionTypeKey as String] as? String == kIOPMAssertionTypePreventUserIdleDisplaySleep &&
                $0[kIOPMAssertionNameKey as String] as? String == "JIKA: Keep the display awake"
            }
        }

        let controller = MacDisplayAwakeController(preferences: defaults)
        controller.start()
        defer { controller.stop() }
        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        try await waitFor { holdsDisplayAssertion() }
        controller.stop()
        try await waitFor { !holdsDisplayAssertion() }
    }

    func testDisplayAwakeModesApplyImmediatelyAndCountOverlappingShares() async throws {
        let suite = "JIKA.DisplayAwake." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var acquired = 0
        var released: [IOPMAssertionID] = []
        let controller = MacDisplayAwakeController(preferences: defaults, acquire: {
            acquired += 1
            return IOPMAssertionID(acquired)
        }, release: { released.append($0) })
        let first = UUID()
        let second = UUID()
        controller.start()
        defer { controller.stop() }

        controller.setSharing(first, active: true)
        XCTAssertEqual(acquired, 0)
        MacScreenSharingPreferences.saveDisplayAwakeMode(.whileSharing, in: defaults)
        XCTAssertEqual(acquired, 0)
        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        try await waitFor { acquired == 1 }
        controller.setSharing(first, active: true)
        controller.setSharing(second, active: true)
        controller.setSharing(first, active: false)
        XCTAssertEqual(acquired, 1)
        XCTAssertTrue(released.isEmpty)
        controller.setSharing(second, active: false)
        XCTAssertEqual(released, [1])

        MacScreenSharingPreferences.saveDisplayAwakeMode(.whileRunning, in: defaults)
        try await waitFor { acquired == 2 }
        controller.setSharing(second, active: true)
        controller.setSharing(second, active: false)
        XCTAssertEqual(released, [1])
        MacScreenSharingPreferences.setDisplayAwakeEnabled(false, in: defaults)
        try await waitFor { released == [1, 2] }
        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        try await waitFor { acquired == 3 }
        controller.stop()
        controller.stop()
        XCTAssertEqual(released, [1, 2, 3])
    }

    func testDisplayAwakeWhileSharingStartsWithFirstFrameAndReleasesOnAccessLoss() async throws {
        let suite = "JIKA.DisplayAwakeCapture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        MacScreenSharingPreferences.saveDisplayAwakeMode(.whileSharing, in: defaults)
        var acquisitions = 0
        var releases: [IOPMAssertionID] = []
        let controller = MacDisplayAwakeController(preferences: defaults, acquire: {
            acquisitions += 1
            return 42
        }, release: { releases.append($0) })
        controller.start()
        defer { controller.stop() }
        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        let fixture = Fixture()
        fixture.displayAwakeController = controller
        let capture = fixture.capture
        capture.start(displayID: fixture.display.id)
        XCTAssertEqual(acquisitions, 0)
        try XCTUnwrap(fixture.recorders.first).emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        XCTAssertEqual(acquisitions, 1)
        capture.setCursorEmbedded(false)
        try XCTUnwrap(fixture.recorders.last).emitFrame(2)
        try await waitFor { fixture.frames == [1, 2] }
        XCTAssertEqual(acquisitions, 1)
        XCTAssertTrue(releases.isEmpty)

        fixture.permitted = false
        try XCTUnwrap(fixture.recorders.last).emitFrame(3)
        try await waitFor { fixture.stops.count == 1 }
        XCTAssertEqual(releases, [42])
        capture.stop()
        XCTAssertEqual(releases, [42])
    }

    private final class LidLeaseProbe: MacClosedLidLease {
        let report: @MainActor (MacLidPowerStatus) -> Void
        private(set) var held: Bool?
        private(set) var stops = 0

        init(report: @escaping @MainActor (MacLidPowerStatus) -> Void) { self.report = report }
        func setHeld(_ value: Bool) { held = value }
        func retryRequest() {}
        func stop() { stops += 1 }
    }

    func testClosedLidLeaseFollowsParentModeAndLastShare() throws {
        let suite = "JIKA.ClosedLid." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var leases: [LidLeaseProbe] = []
        var displayReleases = 0
        let controller = MacDisplayAwakeController(preferences: defaults, acquire: { 42 },
            release: { _ in displayReleases += 1 }, hasLid: true, makeLidLease: { report in
                let lease = LidLeaseProbe(report: report)
                leases.append(lease)
                return lease
            })
        controller.start()
        defer { controller.stop() }

        MacScreenSharingPreferences.setKeepAwakeWithLidClosed(true, in: defaults)
        MacScreenSharingPreferences.saveDisplayAwakeMode(.whileSharing, in: defaults)
        XCTAssertTrue(leases.isEmpty)
        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        let lease = try XCTUnwrap(leases.first)
        XCTAssertEqual(lease.held, false, "Approval can be prepared before sharing requests power")
        let first = UUID(), second = UUID()
        controller.setSharing(first, active: true)
        controller.setSharing(second, active: true)
        controller.setSharing(first, active: false)
        XCTAssertEqual(lease.held, true)
        controller.setSharing(second, active: false)
        XCTAssertEqual(lease.held, false)

        MacScreenSharingPreferences.saveDisplayAwakeMode(.whileRunning, in: defaults)
        XCTAssertEqual(leases.count, 1)
        XCTAssertEqual(lease.held, true)
        lease.report(.requiresApproval)
        XCTAssertEqual(controller.lidStatus, .requiresApproval)
        MacScreenSharingPreferences.setKeepAwakeWithLidClosed(false, in: defaults)
        XCTAssertEqual(lease.stops, 1)
        XCTAssertEqual(displayReleases, 1)
        XCTAssertEqual(controller.lidStatus, .idle)
        MacScreenSharingPreferences.setKeepAwakeWithLidClosed(true, in: defaults)
        let retry = try XCTUnwrap(leases.last)
        lease.report(.failed)
        XCTAssertEqual(controller.lidStatus, .idle, "A late failure belongs to the previous request")
        retry.report(.failed)
        XCTAssertEqual(controller.lidStatus, .failed)
        retry.report(.held)
        XCTAssertEqual(controller.lidStatus, .held)
        MacScreenSharingPreferences.setDisplayAwakeEnabled(false, in: defaults)
        XCTAssertEqual(retry.stops, 1)
        XCTAssertTrue(defaults.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey))

        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        let final = try XCTUnwrap(leases.last)
        controller.stop()
        controller.stop()
        XCTAssertEqual(final.stops, 1)
    }

    func testClosedLidLeaseRequiresALidAndReleasesOnControllerDeinit() async throws {
        for hasLid in [false, true] {
            let suite = "JIKA.LidHardware." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
            MacScreenSharingPreferences.setKeepAwakeWithLidClosed(true, in: defaults)
            var leases: [LidLeaseProbe] = []
            var controller: MacDisplayAwakeController? = MacDisplayAwakeController(preferences: defaults,
                acquire: { 42 }, release: { _ in }, hasLid: hasLid, makeLidLease: { report in
                    let lease = LidLeaseProbe(report: report)
                    leases.append(lease)
                    return lease
                })
            controller?.start()
            XCTAssertEqual(leases.count, hasLid ? 1 : 0)
            controller = nil
            try await waitFor { leases.map(\.stops) == (hasLid ? [1] : []) }
        }
    }

    func testSharingCanRetryOnTheSameDisplayAfterAHostGrantsRecordingAccess() async throws {
        let fixture = Fixture()
        fixture.permitted = false
        var requests = 0
        fixture.requestPermission = {
            requests += 1
            return false
        }

        fixture.capture.start(displayID: fixture.display.id)
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(fixture.recorders.isEmpty)
        XCTAssertEqual(fixture.stops.count, 1)
        XCTAssertEqual(fixture.stops.compactMap { $0 }.count, 1)

        // System Settings makes the grant effective while the request is open; the
        // request's own return value can still describe the previous state.
        fixture.requestPermission = { [unowned fixture] in
            requests += 1
            fixture.permitted = true
            return false
        }
        fixture.capture.start(displayID: fixture.display.id)
        let recorder = try XCTUnwrap(fixture.recorders.first)
        try recorder.emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        XCTAssertEqual(fixture.starts, [fixture.display])
        XCTAssertEqual(requests, 2)
        fixture.capture.stop()
    }

    func testCursorModeReplacementUsesFreshFramesWithoutInterruptingInputOrDisplayVisibility() async throws {
        let fixture = Fixture()
        let capture = fixture.capture
        let display = fixture.display
        capture.start(displayID: display.id)
        let embedded = try XCTUnwrap(fixture.recorders.first)
        try embedded.emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        XCTAssertNil(capture.cursorPosition)
        XCTAssertEqual(fixture.cursorReads, 0)
        capture.setCursorEmbedded(false)
        capture.setCursorEmbedded(false)
        XCTAssertTrue(capture.isReconfiguringCursor)
        XCTAssertTrue(capture.canAcceptInput)
        XCTAssertNil(capture.cursorPosition)
        XCTAssertEqual(fixture.recordedCursorModes, [true, false])
        let local = fixture.recorders[1]
        embedded.reportFailure()
        try embedded.emitFrame(2)
        try local.emitFrame(3)
        try await waitFor { fixture.frames == [1, 3] }
        XCTAssertFalse(capture.isReconfiguringCursor)
        XCTAssertEqual(fixture.starts, [display])
        XCTAssertEqual(fixture.visibility, [true])
        XCTAssertEqual(capture.cursorPosition, CGPoint(x: 0.25, y: 0.75))
        fixture.cursor = CGPoint(x: display.bounds.maxX, y: display.bounds.minY)
        XCTAssertNil(capture.cursorPosition)
        fixture.cursor = CGPoint(x: display.bounds.midX, y: display.bounds.minY - 1)
        XCTAssertNil(capture.cursorPosition)
        fixture.cursor = display.bounds.origin
        XCTAssertEqual(capture.cursorPosition, .zero)
        fixture.permitted = false
        let reads = fixture.cursorReads
        XCTAssertNil(capture.cursorPosition)
        XCTAssertEqual(fixture.cursorReads, reads)
        fixture.permitted = true
        capture.setCursorEmbedded(true)
        try local.emitFrame(4)
        try fixture.recorders[2].emitFrame(5)
        try await waitFor { fixture.frames == [1, 3, 5] }
        XCTAssertNil(capture.cursorPosition)
        XCTAssertEqual(fixture.recordedCursorModes, [true, false, true])
        XCTAssertEqual(fixture.visibility, [true])
        XCTAssertTrue(fixture.stops.isEmpty)
        capture.stop()
    }

    func testCursorModeSelectionBeforeStartAndDuringSleepOnlyStartsTheRequestedRecorder() async throws {
        let fixture = Fixture()
        let capture = fixture.capture
        let display = fixture.display
        capture.setCursorEmbedded(false)
        XCTAssertTrue(fixture.recorders.isEmpty)
        capture.start(displayID: display.id)
        try fixture.recorders[0].emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        XCTAssertNotNil(capture.cursorPosition)
        fixture.state = .asleep
        fixture.post(NSWorkspace.screensDidSleepNotification)
        let reads = fixture.cursorReads
        XCTAssertNil(capture.cursorPosition)
        capture.setCursorEmbedded(true)
        XCTAssertEqual(fixture.recordedCursorModes, [false])
        fixture.state = .awake(display.bounds)
        fixture.post(NSWorkspace.screensDidWakeNotification)
        try fixture.recorders[1].emitFrame(2)
        try await waitFor { fixture.frames == [1, 2] }
        XCTAssertEqual(fixture.recordedCursorModes, [false, true])
        XCTAssertEqual(fixture.visibility, [true, false, true])
        XCTAssertNil(capture.cursorPosition)
        XCTAssertEqual(fixture.cursorReads, reads)
        capture.stop()
    }

    func testConnectionToSleepingDisplayStartsOnItsFirstUsableWakeFrame() async throws {
        let fixture = Fixture()
        let display = fixture.display
        let capture = fixture.capture
        fixture.state = .asleep
        capture.start(displayID: display.id)
        XCTAssertEqual(fixture.visibility, [false])
        XCTAssertTrue(capture.canWakeSelectedDisplay)
        XCTAssertFalse(capture.canAcceptInput)
        fixture.state = .inactive
        fixture.post(NSWorkspace.screensDidWakeNotification)
        fixture.state = .awake(.zero)
        fixture.post(NSWorkspace.screensDidWakeNotification)
        XCTAssertTrue(fixture.recorders.isEmpty)
        XCTAssertTrue(fixture.starts.isEmpty)
        XCTAssertTrue(fixture.stops.isEmpty)

        // Quartz may only publish usable bounds after the last wake notification.
        fixture.state = .awake(display.bounds)
        try await waitFor { fixture.recorders.count == 1 }
        fixture.post(NSWorkspace.screensDidWakeNotification)
        XCTAssertEqual(fixture.selected, [display])
        XCTAssertFalse(capture.canAcceptInput)
        try fixture.recorders[0].emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        XCTAssertEqual(fixture.starts, [display])
        XCTAssertEqual(fixture.visibility, [false, true])
        XCTAssertTrue(capture.canAcceptInput)
        capture.stop()
    }

    func testPendingFirstFrameCannotStartAfterDisplayLossOrAccessRevocation() {
        let invalidate: [(Fixture) -> Void] = [
            { $0.state = .offline }, { $0.permitted = false }, { $0.active = false }
        ]
        for change in invalidate {
            let fixture = Fixture()
            fixture.state = .inactive
            let capture = fixture.capture
            capture.start(displayID: fixture.display.id)
            XCTAssertTrue(fixture.stops.isEmpty)
            XCTAssertTrue(fixture.visibility.isEmpty)
            XCTAssertFalse(capture.canWakeSelectedDisplay)
            fixture.state = .awake(.zero)
            fixture.post(NSWorkspace.screensDidWakeNotification)
            XCTAssertTrue(fixture.visibility.isEmpty)
            XCTAssertFalse(capture.canWakeSelectedDisplay)
            change(fixture)
            fixture.post(NSWorkspace.screensDidWakeNotification)
            XCTAssertEqual(fixture.stops.count, 1)
            XCTAssertNotNil(fixture.stops[0])
            fixture.state = .awake(fixture.display.bounds)
            fixture.post(NSWorkspace.screensDidWakeNotification)
            XCTAssertTrue(fixture.recorders.isEmpty)
            XCTAssertFalse(capture.canAcceptInput)
        }
    }

    func testColdWakeChecksCurrentPermissionsWithoutSubmittingDesktopInput() {
        let fixture = Fixture()
        fixture.state = .asleep
        let capture = fixture.capture
        capture.start(displayID: fixture.display.id)
        defer { capture.stop() }
        XCTAssertFalse(capture.canAcceptInput)
        XCTAssertTrue(capture.wakeSelectedDisplay())
        fixture.accessibilityAllowed = false
        XCTAssertFalse(capture.wakeSelectedDisplay())
        fixture.accessibilityAllowed = true
        fixture.active = false
        XCTAssertFalse(capture.wakeSelectedDisplay())
        fixture.active = true
        fixture.permitted = false
        XCTAssertFalse(capture.wakeSelectedDisplay())
        fixture.permitted = true
        fixture.state = .offline
        XCTAssertFalse(capture.wakeSelectedDisplay())
        XCTAssertEqual(fixture.wakeRequests, 1)
        XCTAssertTrue(fixture.recorders.isEmpty)
    }

    func testSleepSuspendsTheRecorderAndWakeStartsOnlyTheSelectedDisplay() async throws {
        let fixture = Fixture()
        let display = fixture.display
        let capture = fixture.capture
        capture.start(displayID: display.id)
        let first = try XCTUnwrap(fixture.recorders.first)
        try first.emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        XCTAssertEqual(fixture.starts, [display])
        XCTAssertTrue(capture.canAcceptInput)

        // AVFoundation can report an interruption before Quartz or NSWorkspace reports sleep.
        first.reportFailure()
        await Task.yield()
        fixture.state = .asleep
        fixture.post(NSWorkspace.screensDidSleepNotification)
        fixture.post(NSWorkspace.screensDidSleepNotification)
        XCTAssertEqual(fixture.visibility, [true, false])
        XCTAssertTrue(capture.isSuspendedForDisplaySleep)
        XCTAssertTrue(capture.canWakeSelectedDisplay)
        XCTAssertFalse(capture.canAcceptInput)

        // Even if the workspace wakes first, Quartz must confirm that this display is drawable.
        fixture.post(NSWorkspace.screensDidWakeNotification)
        XCTAssertEqual(fixture.recorders.count, 1)
        fixture.state = .awake(display.bounds)
        fixture.post(NSWorkspace.screensDidWakeNotification)
        fixture.post(NSWorkspace.screensDidWakeNotification)
        XCTAssertEqual(fixture.selected, [display, display])
        XCTAssertTrue(capture.isSuspendedForDisplaySleep)
        XCTAssertFalse(capture.canAcceptInput)

        first.reportFailure()
        try first.emitFrame(2)
        try fixture.recorders[1].emitFrame(3)
        try await waitFor { fixture.frames.contains(3) }
        XCTAssertEqual(fixture.frames, [1, 3])
        XCTAssertEqual(fixture.starts, [display])
        XCTAssertEqual(fixture.visibility, [true, false, true])
        XCTAssertTrue(fixture.stops.isEmpty)
        XCTAssertTrue(capture.canAcceptInput)
        XCTAssertFalse(capture.canWakeSelectedDisplay)
        capture.stop()
    }

    func testASelectedSleepingDisplayIsDetectedWithoutAWorkspaceNotification() async throws {
        let fixture = Fixture()
        let capture = fixture.capture
        capture.start(displayID: fixture.display.id)
        let first = try XCTUnwrap(fixture.recorders.first)
        try first.emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        fixture.state = .asleep
        XCTAssertTrue(capture.canWakeSelectedDisplay)
        try first.emitFrame(2)
        try await waitFor { fixture.visibility == [true, false] }
        XCTAssertEqual(fixture.frames, [1])

        fixture.state = .awake(fixture.display.bounds)
        try await waitFor { fixture.recorders.count == 2 }
        try fixture.recorders[1].emitFrame(3)
        try await waitFor { fixture.frames == [1, 3] }
        XCTAssertEqual(fixture.starts, [fixture.display])
        XCTAssertTrue(fixture.stops.isEmpty)
        capture.stop()
    }

    func testSleepNoticeCanResumeThroughQuartzAloneWhenWakeNoticeIsMissing() async throws {
        let fixture = Fixture()
        let display = fixture.display
        let capture = fixture.capture
        capture.start(displayID: display.id)
        try fixture.recorders[0].emitFrame(1)
        try await waitFor { fixture.frames == [1] }

        // Workspace reports sleep first, then Quartz confirms it. Wake will only be visible to Quartz.
        fixture.post(NSWorkspace.screensDidSleepNotification)
        fixture.state = .asleep
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(fixture.recorders.count, 1)
        XCTAssertEqual(fixture.visibility, [true, false])
        fixture.state = .awake(display.bounds)
        try await waitFor { fixture.recorders.count == 2 }
        XCTAssertTrue(capture.isSuspendedForDisplaySleep)
        XCTAssertFalse(capture.canAcceptInput)
        try fixture.recorders[1].emitFrame(2)
        try await waitFor { fixture.frames == [1, 2] }
        XCTAssertEqual(fixture.selected, [display, display])
        XCTAssertEqual(fixture.visibility, [true, false, true])
        XCTAssertTrue(fixture.stops.isEmpty)
        capture.stop()
    }

    func testBriefSleepBetweenQuartzPollsDoesNotLeaveCaptureSuspended() async throws {
        let fixture = Fixture()
        let capture = fixture.capture
        capture.start(displayID: fixture.display.id)
        try fixture.recorders[0].emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        fixture.post(NSWorkspace.screensDidSleepNotification)
        // A brief sleep/wake between Quartz polls has no observable .asleep sample.
        XCTAssertEqual(fixture.recorders.count, 1)
        try await waitFor { fixture.recorders.count == 2 }
        XCTAssertEqual(fixture.visibility, [true, false])
        try fixture.recorders[1].emitFrame(2)
        try await waitFor { fixture.visibility == [true, false, true] }
        XCTAssertTrue(fixture.stops.isEmpty)
        capture.stop()
    }

    func testUnplugGeometryChangeRevokedAccessOrEndedUserSessionCannotResume() async throws {
        let invalidate: [(Fixture) -> Void] = [
            { $0.state = .offline },
            { $0.state = .awake($0.display.bounds.offsetBy(dx: 20, dy: 0)) },
            { $0.permitted = false },
            { $0.active = false }
        ]
        for change in invalidate {
            let fixture = Fixture()
            let capture = fixture.capture
            capture.start(displayID: fixture.display.id)
            try fixture.recorders[0].emitFrame(1)
            try await waitFor { fixture.frames == [1] }
            fixture.state = .asleep
            fixture.post(NSWorkspace.screensDidSleepNotification)
            fixture.state = .awake(fixture.display.bounds)
            change(fixture)
            XCTAssertFalse(capture.canWakeSelectedDisplay)
            fixture.post(NSWorkspace.screensDidWakeNotification)
            XCTAssertEqual(fixture.stops.count, 1)
            XCTAssertNotNil(fixture.stops[0])
            XCTAssertEqual(fixture.recorders.count, 1)
            XCTAssertFalse(capture.canAcceptInput)
        }
    }

    func testExplicitStopWhileSuspendedDoesNotResumeOnWake() async throws {
        let fixture = Fixture()
        fixture.capture.start(displayID: fixture.display.id)
        try fixture.recorders[0].emitFrame(1)
        try await waitFor { fixture.frames == [1] }
        fixture.post(NSWorkspace.screensDidSleepNotification)
        fixture.capture.stop()
        fixture.post(NSWorkspace.screensDidWakeNotification)
        fixture.recorders[0].reportFailure()
        await Task.yield()
        XCTAssertEqual(fixture.recorders.count, 1)
        XCTAssertEqual(fixture.stops.count, 1)
        XCTAssertFalse(fixture.capture.isSuspendedForDisplaySleep)
        XCTAssertFalse(fixture.capture.canWakeSelectedDisplay)
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate())
    }

    @MainActor
    private final class Fixture {
        let display = GuestScreenDisplay(id: 91, bounds: CGRect(x: -300, y: 0, width: 64, height: 32))
        let center = NotificationCenter()
        var state: GuestScreenCapture.DisplayState = .awake(CGRect(x: -300, y: 0, width: 64, height: 32))
        var permitted = true
        var accessibilityAllowed = true
        var wakeRequests = 0
        var requestPermission: () -> Bool = { XCTFail("Unexpected permission prompt"); return false }
        var active = true
        var selected = [GuestScreenDisplay]()
        var recordedCursorModes = [Bool]()
        var cursor: CGPoint? = CGPoint(x: -284, y: 24)
        var cursorReads = 0
        var recorders = [Recording]()
        var starts = [GuestScreenDisplay?]()
        var visibility = [Bool]()
        var frames = [Int64]()
        var stops = [String?]()
        var displayAwakeController: MacDisplayAwakeController?

        lazy var capture: GuestScreenCapture = {
            var environment = GuestScreenCapture.Environment()
            environment.displayAwakeController = displayAwakeController
            environment.center = center
            environment.sessionActive = { [unowned self] in active }
            environment.hasAccess = { [unowned self] in permitted }
            environment.hasAccessibilityAccess = { [unowned self] in accessibilityAllowed }
            environment.requestDisplayWake = { [unowned self] in wakeRequests += 1; return true }
            environment.requestAccess = { [unowned self] in requestPermission() }
            environment.displayState = { [unowned self] id in id == display.id ? state : .offline }
            environment.inputBounds = { [unowned self] id in id == display.id ? display.bounds : nil }
            environment.cursorLocation = { [unowned self] in
                cursorReads += 1
                return cursor
            }
            environment.makeRecorder = { [unowned self] screen, embedded, _, onStop in
                selected.append(screen)
                recordedCursorModes.append(embedded)
                let recording = Recording(onStop: onStop)
                recorders.append(recording)
                return recording
            }
            return GuestScreenCapture(
                onFrame: { [unowned self] _, time in frames.append(time.value) },
                onStart: { [unowned self] in starts.append($0) },
                onStop: { [unowned self] in stops.append($0) },
                onVisibility: { [unowned self] in visibility.append($0) },
                environment: environment
            )
        }()

        func post(_ name: Notification.Name) { center.post(name: name, object: nil) }
    }

    final class Recording: GuestDisplayRecording {
        let frames: AsyncStream<DisplayRecorder.Frame>
        private let writer: AsyncStream<DisplayRecorder.Frame>.Continuation
        private let onStop: @Sendable (String?) -> Void
        private let stopped = OSAllocatedUnfairLock(initialState: false)
        var acceptsFrames: Bool { stopped.withLock { !$0 } }
        var hasVisibleContent: Bool { acceptsFrames }

        init(onStop: @escaping @Sendable (String?) -> Void) {
            (frames, writer) = AsyncStream<DisplayRecorder.Frame>.makeStream(bufferingPolicy: .bufferingNewest(1))
            self.onStop = onStop
        }

        func start() async throws {}
        func stop(diagnostic: String?) {
            stopped.withLock { $0 = true }
            writer.finish()
        }
        func reportFailure() {
            stop(diagnostic: nil)
            onStop("Capture interrupted")
        }

        func emitFrame(_ number: Int64, width: Int = 64, height: Int = 32) throws {
            let pixels = try GuestVideoTestSource.makeBuffer(width: width, height: height, index: Int(number))
            let format = try CMVideoFormatDescription(imageBuffer: pixels)
            let sample = try CMSampleBuffer(imageBuffer: pixels, formatDescription: format,
                                            sampleTiming: CMSampleTimingInfo(duration: .invalid,
                                              presentationTimeStamp: CMTime(value: number, timescale: 30),
                                              decodeTimeStamp: .invalid))
            writer.yield(try XCTUnwrap(DisplayRecorder.Frame(sample)))
        }
    }
}
