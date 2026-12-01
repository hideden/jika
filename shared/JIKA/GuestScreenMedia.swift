#if os(macOS)
import AppKit
import CoreGraphics
import AVFoundation
import CoreMedia
import CoreMediaIO.CMIOSampleBuffer
import CoreVideo
import IOKit.pwr_mgt
import os

struct MacScreenCaptureAccess {
    var preflight: () -> Bool = { CGPreflightScreenCaptureAccess() }
    var request: () -> Bool = { CGRequestScreenCaptureAccess() }

    func check(requestIfNeeded: Bool) -> Bool {
        if preflight() { return true }
        guard requestIfNeeded else { return false }
        return request() || preflight()
    }

    static var recoveryInstructions: String {
        L(.permissionScreenRecordingReopenHint(JIKABrand.name))
    }
}

enum GuestScreenSystemSession {
    static var isActive: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey] as? Bool == true && session[kCGSessionLoginDoneKey] as? Bool == true
    }
}

struct GuestScreenDisplayOption: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let isMain: Bool
}

struct GuestScreenDisplay: Equatable {
    let id: CGDirectDisplayID
    let bounds: CGRect

    func point(x: Double, y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
              bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite,
              bounds.width >= 1, bounds.height >= 1 else { return nil }
        // Keep edge samples inside this display even when Quartz rounds to points.
        return CGPoint(x: min(bounds.minX + x * bounds.width, bounds.maxX - 1),
                       y: min(bounds.minY + y * bounds.height, bounds.maxY - 1))
    }

    func normalizedCursorPosition(_ point: CGPoint) -> CGPoint? {
        // Quartz capture and pointer coordinates use the top-left of the main display.
        // Shared edges belong to the next display, including on negative-origin desktops.
        guard point.x.isFinite, point.y.isFinite, bounds.width > 0, bounds.height > 0,
              point.x >= bounds.minX, point.x < bounds.maxX,
              point.y >= bounds.minY, point.y < bounds.maxY else { return nil }
        return CGPoint(x: (point.x - bounds.minX) / bounds.width,
                       y: (point.y - bounds.minY) / bounds.height)
    }

    static func activeBounds(for id: CGDirectDisplayID) -> CGRect? {
        guard id != kCGNullDirectDisplay, CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0,
              CGDisplayIsInMirrorSet(id) == 0 else { return nil }
        let bounds = CGDisplayBounds(id)
        return bounds.width > 0 && bounds.height > 0 ? bounds : nil
    }
}

@MainActor
final class GuestScreenCapture {
    private let onFrame: @MainActor (CVPixelBuffer, CMTime) async -> Void
    private let onStart: @MainActor (GuestScreenDisplay?) -> Void
    private let onStop: @MainActor (String?) -> Void
    private let onVisibility: @MainActor (Bool) -> Void
    private var runID: UUID?
    private var interruptionObserver: CaptureSessionObserver?
    enum DisplayState {
        case offline, asleep, inactive, awake(CGRect)
    }

    struct Environment {
        var displayAwakeController: MacDisplayAwakeController?
        var sessionActive = { GuestScreenSystemSession.isActive }
        var hasAccess = { CGPreflightScreenCaptureAccess() }
        var requestAccess = { CGRequestScreenCaptureAccess() }
        var hasAccessibilityAccess: @MainActor () -> Bool = { GuestScreenInput.isTrusted }
        var requestDisplayWake: @MainActor () -> Bool = { GuestDisplayWake.request() }
        var displayState: (CGDirectDisplayID) -> DisplayState = { id in
            guard id != kCGNullDirectDisplay, CGDisplayIsOnline(id) != 0 else { return .offline }
            if CGDisplayIsAsleep(id) != 0 { return .asleep }
            guard CGDisplayIsActive(id) != 0 else { return .inactive }
            return .awake(CGDisplayBounds(id))
        }
        var inputBounds = GuestScreenDisplay.activeBounds(for:)
        var center = NSWorkspace.shared.notificationCenter
        var cursorLocation: () -> CGPoint? = { CGEvent(source: nil)?.location }
        var makeRecorder: (GuestScreenDisplay, Bool, DispatchQueue, @escaping @Sendable (String?) -> Void) -> any GuestDisplayRecording = {
            DisplayRecorder(displayID: $0.id, expectedBounds: $0.bounds, capturesCursor: $1, sessionQueue: $2, onStop: $3)
        }
    }

    private let environment: Environment
    private let displayAwakeController: MacDisplayAwakeController
    // Use one session queue across wake cycles: the old AV session stops before its successor starts.
    private let sessionQueue = DispatchQueue(label: "dev.hideden.jika.guest-capture-session")
    private(set) var requestedDisplayID: CGDirectDisplayID?
    private var selectedDisplay: GuestScreenDisplay?
    private var recorder: (any GuestDisplayRecording)?
    private var recorderID: UUID?
    private var publishedStart = false
    private(set) var isCursorEmbedded = true
    private var suspended = false
    private var waitForQuartzSleepUntil: ContinuousClock.Instant?
    private var idleSleepAssertion: IOPMAssertionID?
    private var recorderError: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var startupTimeout: Task<Void, Never>?
    private var delivery: Task<Void, Never>?
    private var sessionWatch: Task<Void, Never>?

    init(onFrame: @escaping @MainActor (CVPixelBuffer, CMTime) async -> Void,
         onStart: @escaping @MainActor (GuestScreenDisplay?) -> Void,
         onStop: @escaping @MainActor (String?) -> Void,
         onVisibility: @escaping @MainActor (Bool) -> Void = { _ in },
         environment: Environment = Environment()) {
        self.onFrame = onFrame
        self.onStart = onStart
        self.onStop = onStop
        self.onVisibility = onVisibility
        self.environment = environment
        displayAwakeController = environment.displayAwakeController ?? .shared
    }

    var isSuspendedForDisplaySleep: Bool {
        guard let requestedDisplayID else { return false }
        if suspended { return true }
        switch environment.displayState(requestedDisplayID) {
        case .asleep: return true
        case .inactive: return selectedDisplay != nil
        case .offline, .awake: return false
        }
    }

    var canWakeSelectedDisplay: Bool {
        guard isSuspendedForDisplaySleep, let requestedDisplayID, environment.sessionActive(),
              environment.hasAccess(), environment.hasAccessibilityAccess() else { return false }
        switch environment.displayState(requestedDisplayID) {
        case .asleep, .inactive: return true
        case .awake(let bounds): return selectedDisplay == nil || bounds == selectedDisplay?.bounds
        case .offline: return false
        }
    }

    func wakeSelectedDisplay() -> Bool {
        canWakeSelectedDisplay && environment.requestDisplayWake()
    }

    var isReconfiguringCursor: Bool { publishedStart && !suspended && startupTimeout != nil }

    var canAcceptInput: Bool {
        // Switching how we draw the pointer leaves the existing display authorization intact.
        // In particular an in-flight button-up still needs to reach that same display.
        if isReconfiguringCursor { return selectedDisplayIsAvailable }
        return !suspended && startupTimeout == nil && recorder?.hasVisibleContent == true
    }

    private var selectedDisplayIsAvailable: Bool {
        guard let display = selectedDisplay, environment.sessionActive(), environment.hasAccess(),
              case .awake(let bounds) = environment.displayState(display.id) else { return false }
        return bounds == display.bounds
    }

    var cursorPosition: CGPoint? {
        guard !isCursorEmbedded, !isReconfiguringCursor, canAcceptInput, selectedDisplayIsAvailable,
              let display = selectedDisplay, let location = environment.cursorLocation() else { return nil }
        return display.normalizedCursorPosition(location)
    }

    func setCursorEmbedded(_ embedded: Bool) {
        guard embedded != isCursorEmbedded else { return }
        isCursorEmbedded = embedded
        guard recorder != nil else { return }
        // Start a new capture generation so previously queued frames cannot cross the mode
        // boundary, and even a stationary desktop supplies a fresh, correctly composed image.
        stopRecorder()
        reconcileDisplay()
    }

    deinit {
        if publishedStart, let id = runID {
            let controller = displayAwakeController
            Task { @MainActor in controller.setSharing(id, active: false) }
        }
        if let idleSleepAssertion { IOPMAssertionRelease(idleSleepAssertion) }
        recorderError?.cancel()
        preparation?.cancel()
        startupTimeout?.cancel()
        delivery?.cancel()
        sessionWatch?.cancel()
        recorder?.stop(diagnostic: nil)
    }

    static func displayOptions() -> [GuestScreenDisplayOption] {
        let main = CGMainDisplayID()
        let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
        var seen = Set<CGDirectDisplayID>()
        return NSScreen.screens.compactMap { screen -> GuestScreenDisplayOption? in
            guard let id = (screen.deviceDescription[screenNumber] as? NSNumber)?.uint32Value,
                  isDisplayAvailable(id), seen.insert(id).inserted else { return nil }
            return GuestScreenDisplayOption(id: id, name: screen.localizedName, isMain: id == main)
        }.sorted { first, second in
            if first.isMain != second.isMain { return first.isMain }
            if first.name != second.name { return first.name.localizedStandardCompare(second.name) == .orderedAscending }
            return first.id < second.id
        }
    }

    private static func isDisplayAvailable(_ id: CGDirectDisplayID) -> Bool {
        id != kCGNullDirectDisplay && CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
    }

    private static let displayUnavailable = L("screen.display.share.failed")
    private static let noStartupFrame = L("screen.display.video.missing")

    private static func hasUsableBounds(_ bounds: CGRect) -> Bool {
        bounds.origin.x.isFinite && bounds.origin.y.isFinite && bounds.width.isFinite && bounds.height.isFinite &&
            bounds.width > 0 && bounds.height > 0
    }

    func start(displayID: CGDirectDisplayID? = nil) {
        guard runID == nil else { return }
        guard environment.sessionActive() else {
            GuestDiagnostics.record("host.capture.stop.session-inactive")
            onStop(L("screen.sharing.session.hint"))
            return
        }
        let requested = displayID ?? CGMainDisplayID()
        switch environment.displayState(requested) {
        case .awake(let bounds) where Self.hasUsableBounds(bounds):
            selectedDisplay = GuestScreenDisplay(id: requested, bounds: bounds)
        case .asleep, .inactive, .awake:
            // Quartz may not have usable geometry until this particular display wakes.
            guard displayID != nil else {
                onStop(Self.displayUnavailable)
                return
            }
        case .offline:
            onStop(Self.displayUnavailable)
            return
        }
        let id = UUID()
        runID = id
        requestedDisplayID = requested
        // Only the host's explicit start action can prompt for capture access.
        let access = MacScreenCaptureAccess(preflight: environment.hasAccess, request: environment.requestAccess)
        let permitted = access.check(requestIfNeeded: true)
        guard runID == id else { return }
        guard permitted else {
            finish(reason: MacScreenCaptureAccess.recoveryInstructions, diagnostic: "host.capture.stop.permission-denied")
            return
        }
        interruptionObserver = CaptureSessionObserver(center: environment.center) { [weak self] event in
            guard let self, self.runID == id else { return }
            switch event {
            case NSWorkspace.screensDidSleepNotification:
                // The notice can precede Quartz, and a corresponding wake notice is not guaranteed.
                self.waitForQuartzSleepUntil = ContinuousClock.now + .seconds(1)
                self.pauseForDisplaySleep()
            case NSWorkspace.screensDidWakeNotification:
                self.waitForQuartzSleepUntil = nil
                self.reconcileDisplay()
            case NSWorkspace.willSleepNotification:
                self.finish(reason: L("screen.sharing.ended.sleep"),
                            diagnostic: "host.capture.stop.workspace-system-sleep")
            default:
                self.finish(reason: L("screen.sharing.ended.user.switch"),
                            diagnostic: "host.capture.stop.workspace-session-resigned")
            }
        }
        // Quartz and the workspace notifications can disagree briefly during a power transition.
        // Keep checking the selected display even when there is no recorder or frame delivery.
        sessionWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.runID == id else { return }
                self.reconcileDisplay()
            }
        }
        reconcileDisplay()
    }

    func stop() {
        finish(diagnostic: "host.capture.stop.requested")
    }

    private func reconcileDisplay() {
        guard let display = activeDisplayForCapture(), recorder == nil else { return }
        let id = UUID()
        recorderID = id
        let recorder = environment.makeRecorder(display, isCursorEmbedded, sessionQueue) { [weak self] reason in
            Task { @MainActor [weak self] in
                self?.handleRecorderFailure(reason ?? Self.noStartupFrame, id: id, display: display)
            }
        }
        self.recorder = recorder
        startupTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.recorderID == id, self.activeDisplayForCapture() == display else { return }
            self.finish(reason: Self.noStartupFrame, diagnostic: "host.capture.stop.first-frame-timeout")
        }
        preparation = Task { @MainActor [weak self] in
            do {
                try await recorder.start()
                guard let self, self.recorderID == id, !Task.isCancelled, recorder.acceptsFrames,
                      self.activeDisplayForCapture() == display else { return }
                self.preparation = nil
                self.startDelivery(from: recorder, id: id, display: display)
            } catch {
                guard let self, self.recorderID == id, !Task.isCancelled else { return }
                self.handleRecorderFailure(error.localizedDescription, id: id, display: display)
            }
        }
    }

    private func handleRecorderFailure(_ reason: String, id: UUID, display: GuestScreenDisplay) {
        guard recorderID == id, recorderError == nil, activeDisplayForCapture() == display else { return }
        // AVFoundation's interruption sometimes arrives just before the display power notification.
        recorderError = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, self.recorderID == id, self.activeDisplayForCapture() == display else { return }
            self.finish(reason: reason, diagnostic: "host.capture.stop.avf-failed")
        }
    }

    private func startDelivery(from recorder: any GuestDisplayRecording, id: UUID, display: GuestScreenDisplay) {
        delivery = Task { @MainActor [weak self] in
            for await frame in recorder.frames {
                guard let self, self.recorderID == id, !Task.isCancelled, recorder.acceptsFrames,
                      self.activeDisplayForCapture() == display else { return }
                if self.startupTimeout != nil, recorder.hasVisibleContent {
                    let becameVisible = !self.publishedStart || self.suspended
                    self.startupTimeout?.cancel()
                    self.startupTimeout = nil
                    self.suspended = false
                    if !self.publishedStart {
                        self.publishedStart = true
                        self.preventIdleSystemSleep()
                        if let runID = self.runID { self.displayAwakeController.setSharing(runID, active: true) }
                        self.onStart(self.environment.inputBounds(display.id) == display.bounds ? display : nil)
                    }
                    guard self.recorderID == id else { return }
                    if becameVisible {
                        GuestDiagnostics.record("host.capture.visible")
                        self.onVisibility(true)
                    }
                }
                guard self.recorderID == id, self.canAcceptInput else { continue }
                await self.onFrame(frame.pixels, frame.presentationTime)
            }
        }
    }

    private func activeDisplayForCapture() -> GuestScreenDisplay? {
        guard let requestedDisplayID else { return nil }
        guard environment.sessionActive() else {
            finish(reason: L("screen.sharing.ended.user.switch"),
                   diagnostic: "host.capture.stop.session-inactive")
            return nil
        }
        guard environment.hasAccess() else {
            finish(reason: MacScreenCaptureAccess.recoveryInstructions, diagnostic: "host.capture.stop.permission-revoked")
            return nil
        }
        switch environment.displayState(requestedDisplayID) {
        case .offline:
            finish(reason: Self.displayUnavailable, diagnostic: "host.capture.stop.display-disconnected")
        case .inactive where selectedDisplay == nil:
            // An unconfigured display has never supplied a usable capture target.
            return nil
        case .inactive, .asleep:
            // On lid close the selected panel can go inactive before any sleep notice.
            // Keep the share and its display ID until Quartz reports it awake or disconnected.
            waitForQuartzSleepUntil = nil
            pauseForDisplaySleep()
        case .awake(let bounds):
            if let deadline = waitForQuartzSleepUntil {
                guard ContinuousClock.now >= deadline else { return nil }
                waitForQuartzSleepUntil = nil
            }
            if let selectedDisplay {
                if suspended && !Self.hasUsableBounds(bounds) { return nil }
                guard bounds == selectedDisplay.bounds else {
                    finish(reason: Self.displayUnavailable, diagnostic: "host.capture.stop.display-geometry-changed")
                    return nil
                }
                return selectedDisplay
            }
            guard Self.hasUsableBounds(bounds) else { return nil }
            let display = GuestScreenDisplay(id: requestedDisplayID, bounds: bounds)
            selectedDisplay = display
            return display
        }
        return nil
    }

    private func pauseForDisplaySleep() {
        let changed = !suspended
        suspended = true
        stopRecorder()
        if changed {
            GuestDiagnostics.record("host.capture.paused.display-sleep")
            onVisibility(false)
        }
    }

    private func preventIdleSystemSleep() {
        var assertion = IOPMAssertionID()
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 L("screen.sharing.active") as CFString, &assertion)
        if result == kIOReturnSuccess {
            idleSleepAssertion = assertion
        } else {
            GuestDiagnostics.record("host.capture.idle-system-sleep-assertion-failed code=\(result)")
        }
    }

    private func stopRecorder(diagnostic: String? = nil) {
        // Invalidate all pending frame, error and start callbacks before stopping AVFoundation.
        recorderID = nil
        recorderError?.cancel()
        recorderError = nil
        preparation?.cancel()
        preparation = nil
        startupTimeout?.cancel()
        startupTimeout = nil
        delivery?.cancel()
        delivery = nil
        if let recorder { recorder.stop(diagnostic: diagnostic) }
        else if let diagnostic { GuestDiagnostics.record(diagnostic) }
        recorder = nil
    }

    private func finish(reason: String? = nil, diagnostic: String? = nil) {
        guard let id = runID else { return }
        runID = nil
        if publishedStart { displayAwakeController.setSharing(id, active: false) }
        interruptionObserver = nil
        sessionWatch?.cancel()
        sessionWatch = nil
        stopRecorder(diagnostic: diagnostic)
        if let idleSleepAssertion {
            IOPMAssertionRelease(idleSleepAssertion)
            self.idleSleepAssertion = nil
        }
        requestedDisplayID = nil
        selectedDisplay = nil
        suspended = false
        publishedStart = false
        waitForQuartzSleepUntil = nil
        onStop(reason)
    }
}

private final class CaptureSessionObserver {
    private let center: NotificationCenter
    private var tokens: [any NSObjectProtocol] = []

    @MainActor
    init(center: NotificationCenter, onEvent: @escaping @MainActor (Notification.Name) -> Void) {
        self.center = center
        tokens = [
            NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
            NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onEvent(name) }
            }
        }
    }

    deinit {
        for token in tokens { center.removeObserver(token) }
    }
}

protocol GuestDisplayRecording: AnyObject, Sendable {
    var frames: AsyncStream<DisplayRecorder.Frame> { get }
    var hasVisibleContent: Bool { get }
    var acceptsFrames: Bool { get }
    func start() async throws
    func stop(diagnostic: String?)
}

final class DisplayRecorder: NSObject, GuestDisplayRecording, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Frame: @unchecked Sendable {
        let pixels: CVPixelBuffer
        let presentationTime: CMTime

        init?(_ sample: CMSampleBuffer) {
            guard sample.isValid, CMSampleBufferDataIsReady(sample), let pixels = sample.imageBuffer,
                  CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA else { return nil }
            self.pixels = pixels
            let time = sample.presentationTimeStamp
            presentationTime = time.isNumeric ? time : CMClockGetTime(CMClockGetHostTimeClock())
        }

        func matchesDisplayAspect(_ bounds: CGRect) -> Bool {
            let width = Double(CVPixelBufferGetWidth(pixels))
            let height = Double(CVPixelBufferGetHeight(pixels))
            return width >= 2 && height >= 2 && abs(height - width * bounds.height / bounds.width) <= 4
        }
    }

    struct FrameChanges {
        private var previous: CVPixelBuffer?

        mutating func shouldDeliver(_ pixels: CVPixelBuffer) -> Bool {
            if let previous, Self.samePixels(previous, pixels) { return false }
            // AVFoundation cannot recycle this capture buffer while we retain it.
            previous = pixels
            return true
        }

        // Frame accepts only packed BGRA. Padding after the last pixel of each row
        // can vary between otherwise identical capture buffers.
        private static func samePixels(_ previous: CVPixelBuffer, _ current: CVPixelBuffer) -> Bool {
            let width = CVPixelBufferGetWidth(current)
            let height = CVPixelBufferGetHeight(current)
            guard CVPixelBufferGetWidth(previous) == width, CVPixelBufferGetHeight(previous) == height else { return false }
            if previous === current { return true }
            guard CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
            guard CVPixelBufferLockBaseAddress(current, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(current, .readOnly) }
            guard let oldBase = CVPixelBufferGetBaseAddress(previous),
                  let newBase = CVPixelBufferGetBaseAddress(current) else { return false }
            let oldStride = CVPixelBufferGetBytesPerRow(previous)
            let newStride = CVPixelBufferGetBytesPerRow(current)
            let visibleBytes = width * 4
            if oldStride == visibleBytes && newStride == visibleBytes {
                return memcmp(oldBase, newBase, visibleBytes * height) == 0
            }
            for row in 0..<height {
                if memcmp(oldBase + row * oldStride, newBase + row * newStride, visibleBytes) != 0 { return false }
            }
            return true
        }
    }

    private struct State {
        var stopped = false
        var visible = false
        var reportedInvalidStartupSample = false
        var reportedMismatchedSample = false
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    let frames: AsyncStream<Frame>
    private let writer: AsyncStream<Frame>.Continuation
    private let displayID: CGDirectDisplayID
    private let expectedBounds: CGRect
    private let capturesCursor: Bool
    private let onStop: @Sendable (String?) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    // AVFoundation start/stop/configuration can block and must run in order.
    private let sessionQueue: DispatchQueue
    private let sampleQueue = DispatchQueue(label: "dev.hideden.jika.guest-capture-samples")
    // Used only on sampleQueue. A new recorder always publishes its first picture.
    private var frameChanges = FrameChanges()
    private var lastCursorVisible: Bool?
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private var notices: [any NSObjectProtocol] = []

    init(displayID: CGDirectDisplayID, expectedBounds: CGRect, capturesCursor: Bool,
         sessionQueue: DispatchQueue, onStop: @escaping @Sendable (String?) -> Void) {
        (frames, writer) = AsyncStream<Frame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.displayID = displayID
        self.expectedBounds = expectedBounds
        self.capturesCursor = capturesCursor
        self.sessionQueue = sessionQueue
        self.onStop = onStop
    }

    var hasVisibleContent: Bool { state.withLock { !$0.stopped && $0.visible } }
    var acceptsFrames: Bool { state.withLock { !$0.stopped } }

    func start() async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [self] in
                do {
                    try startSession()
                    completion.resume()
                } catch {
                    completion.resume(throwing: error)
                }
            }
        }
    }

    func stop(diagnostic: String? = nil) {
        end(report: false, diagnostic: diagnostic)
    }

    private func startSession() throws {
        guard !state.withLock({ $0.stopped }) else { throw CancellationError() }
        guard GuestScreenSystemSession.isActive, CGPreflightScreenCaptureAccess(),
              CGDisplayIsActive(displayID) != 0, CGDisplayIsAsleep(displayID) == 0,
              CGDisplayBounds(displayID) == expectedBounds,
              let input = AVCaptureScreenInput(displayID: displayID) else {
            throw Failure(L("screen.display.capture.start.failed"))
        }
        input.minFrameDuration = CMTime(value: 1, timescale: GuestVideoQuality.high.framesPerSecond)
        input.capturesCursor = capturesCursor
        input.capturesMouseClicks = false
        // The encoder fits the actual capture pixels to the current quality. A
        // second resize based on display-mode dimensions loses detail on Retina.
        input.scaleFactor = 1
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        try configure(input)
        observeNotifications()
        guard !state.withLock({ $0.stopped }) else { throw CancellationError() }
        session.startRunning()
        guard session.isRunning, acceptsFrames else {
            throw Failure(L("screen.capture.start.failed"))
        }
    }

    private func configure(_ input: AVCaptureScreenInput) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else {
            throw Failure(L("screen.capture.display.failed"))
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            throw Failure(L("screen.capture.frame.unreadable"))
        }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: sampleQueue)
    }

    private func observeNotifications() {
        let center = NotificationCenter.default
        notices = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                let diagnostic = error.map { "host.capture.stop.avf-runtime-error code=\($0.code)" }
                    ?? "host.capture.stop.avf-runtime-error"
                self?.end(report: true, reason: error?.localizedDescription ?? L("screen.capture.error"),
                          diagnostic: diagnostic)
            },
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
                self?.end(report: true, reason: L("screen.capture.interrupted"),
                          diagnostic: "host.capture.stop.avf-interrupted")
            },
            center.addObserver(forName: AVCaptureSession.didStopRunningNotification, object: session, queue: nil) { [weak self] _ in
                self?.end(report: true, reason: L("screen.capture.ended"), diagnostic: "host.capture.stop.avf-stopped")
            }
        ]
    }

    private func end(report: Bool, reason: String? = nil, diagnostic: String?) {
        let shouldStop = state.withLock { state in
            guard !state.stopped else { return false }
            state.stopped = true
            state.visible = false
            if let diagnostic { GuestDiagnostics.record(diagnostic) }
            return true
        }
        guard shouldStop else { return }
        writer.finish()
        if report { onStop(reason) }
        sessionQueue.async { [self] in
            for notice in notices { NotificationCenter.default.removeObserver(notice) }
            notices.removeAll()
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        receive(sampleBuffer)
    }

    func receive(_ sampleBuffer: CMSampleBuffer) {
        guard acceptsFrames else { return }
        guard let frame = Frame(sampleBuffer) else {
            if hasVisibleContent {
                end(report: true, reason: L("screen.sharing.frames.missing"),
                    diagnostic: "host.capture.stop.invalid-sample")
            } else {
                reportSampleOnce("host.capture.sample.invalid-during-start", flag: \.reportedInvalidStartupSample)
            }
            return
        }
        // Drop a mismatched sample before it can displace the latest usable frame.
        guard frame.matchesDisplayAspect(expectedBounds) else {
            reportSampleOnce("host.capture.sample.aspect-mismatch", flag: \.reportedMismatchedSample)
            return
        }
        guard state.withLock({ state in
            guard !state.stopped else { return false }
            state.visible = true
            return true
        }) else { return }
        if capturesCursor { recordCursorVisibility(in: sampleBuffer) }
        if frameChanges.shouldDeliver(frame.pixels) { writer.yield(frame) }
    }

    private func recordCursorVisibility(in sample: CMSampleBuffer) {
        guard let metadataKey = kCMIOSampleBufferAttachmentKey_MouseAndKeyboardModifiers?.takeUnretainedValue(),
              let cursorKey = kCMIOSampleBufferAttachment_MouseAndKeyboardModifiersKey_CursorIsVisible?.takeUnretainedValue(),
              let metadata = CMGetAttachment(sample, key: metadataKey, attachmentModeOut: nil) as? NSDictionary,
              let visible = metadata[cursorKey] as? NSNumber,
              CFGetTypeID(visible) == CFBooleanGetTypeID(), visible.boolValue != lastCursorVisible else { return }
        lastCursorVisible = visible.boolValue
        GuestDiagnostics.record(visible.boolValue ? "host.capture.cursor.visible" : "host.capture.cursor.hidden")
    }

    private func reportSampleOnce(_ diagnostic: String, flag: WritableKeyPath<State, Bool>) {
        state.withLock { state in
            guard !state.stopped, !state[keyPath: flag] else { return }
            state[keyPath: flag] = true
            GuestDiagnostics.record(diagnostic)
        }
    }
}
#endif
