import AVFoundation
import CoreAudio
import XCTest
@testable import JIKA

@MainActor
final class SyntheticMacMicrophone: MacScreenMicrophoneInput {
    var permission: () async -> Bool = { true }
    var validationError: ScreenMicrophoneCapture.Failure?
    var requested = 0
    var started = 0
    var stopped = 0
    var sink: MacMicrophoneSamples?

    func authorize() async -> Bool {
        requested += 1
        return await permission()
    }

    func start(_ tap: ScreenMicrophoneTap) async throws {
        started += 1
        sink = MacMicrophoneSamples(tap: tap)
    }

    func validate() throws { if let validationError { throw validationError } }
    func stop() { stopped += 1; sink = nil }

    // Feed the actual AVCapture output adapter, converter and sequence clock.
    static func sample(start: Int64 = 0, level: Float = 0.25, frames: Int = 4_800) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let description = try CMAudioFormatDescription(audioStreamBasicDescription: format.streamDescription.pointee)
        let block = try CMBlockBuffer(length: frames * 4)
        try [Float](repeating: level, count: frames).withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(value: start, timescale: 48_000),
                                        decodeTimeStamp: .invalid)
        return try CMSampleBuffer(dataBuffer: block, formatDescription: description, numSamples: frames,
                                  sampleTimings: [timing], sampleSizes: [4])
    }
}

@MainActor
final class SyntheticMacMicrophoneOutput: ScreenMicrophoneOutput {
    var onFailure: (() -> Void)?
    var packets: [ScreenAudioPacket] = []
    var started = 0
    var stopped = 0
    func start() async throws { started += 1 }
    func enqueue(_ packet: ScreenAudioPacket) { packets.append(packet) }
    func stop() { stopped += 1 }
}

@MainActor
final class MacScreenMicrophoneCaptureTests: XCTestCase {
    func testRejectsVirtualMicrophoneAcrossBuildsAndWrappedAggregates() {
        let builtin = kAudioDeviceTransportTypeBuiltIn
        XCTAssertTrue(MacMicrophoneSamples.safeInput(uid: "BuiltInMic", name: "Mic", transport: builtin))
        for uid in ["dev.hideden.jika-mac.dev.screen-microphone.501", "dev.hideden.jika-mac.screen-microphone.502"] {
            XCTAssertFalse(MacMicrophoneSamples.safeInput(uid: uid, name: "renamed", transport: builtin))
        }
        XCTAssertFalse(MacMicrophoneSamples.safeInput(uid: "other", name: "JIKA Microphone", transport: builtin))
        XCTAssertFalse(MacMicrophoneSamples.safeInput(uid: "mix", name: "Mix", transport: kAudioDeviceTransportTypeAggregate))
    }

    func testDeniedPermissionAndConcurrentViewersNeverOpenInput() async throws {
        let input = SyntheticMacMicrophone()
        let first = ScreenMicrophoneCapture(input: input)
        defer { first.stop() }
        input.permission = { false }
        do {
            try await first.start(onPacket: { _ in XCTFail() }, onFailure: { _ in XCTFail() })
            XCTFail("Denied microphone started")
        } catch {
            XCTAssertEqual(error as? ScreenMicrophoneCapture.Failure, .permissionDenied)
        }
        XCTAssertEqual(input.started, 0)
        input.permission = { true }
        try await first.start(onPacket: { _ in XCTFail() }, onFailure: { _ in XCTFail() })
        let other = SyntheticMacMicrophone()
        do {
            try await ScreenMicrophoneCapture(input: other).start(onPacket: { _ in XCTFail() }, onFailure: { _ in XCTFail() })
            XCTFail("Another screen captured the same microphone")
        } catch {
            XCTAssertEqual(error as? ScreenMicrophoneCapture.Failure, .busy)
        }
        XCTAssertEqual(other.requested, 0)
    }

    func testStopWhilePromptPendingDoesNotActivateAfterApproval() async throws {
        let input = SyntheticMacMicrophone()
        var prompt: CheckedContinuation<Bool, Never>?
        input.permission = { await withCheckedContinuation { prompt = $0 } }
        let source = ScreenMicrophoneCapture(input: input)
        let attempt = Task { try await source.start(onPacket: { _ in XCTFail() }, onFailure: { _ in XCTFail() }) }
        while prompt == nil { await Task.yield() }
        source.stop()
        prompt?.resume(returning: true)
        do { try await attempt.value; XCTFail("Started after cancellation") } catch is CancellationError {}
        XCTAssertEqual(input.started, 0)
        XCTAssertNil(input.sink)
    }

    func testRouteAndPermissionChangesStopEvenWithoutSamples() async throws {
        for reason in [ScreenMicrophoneCapture.Failure.routeChanged, .permissionDenied] {
            let input = SyntheticMacMicrophone()
            let source = ScreenMicrophoneCapture(input: input)
            let failed = expectation(description: "Capture stopped")
            try await source.start(onPacket: { _ in XCTFail() }, onFailure: {
                XCTAssertEqual($0 as? ScreenMicrophoneCapture.Failure, reason)
                failed.fulfill()
            })
            input.validationError = reason
            await fulfillment(of: [failed], timeout: 2)
            XCTAssertNil(input.sink)
            XCTAssertEqual(input.stopped, 1)
        }
    }

    func testShortCaptureCallbacksTolerateClockRoundingButPreserveLoss() async throws {
        let tap = ScreenMicrophoneTap()
        let sink = MacMicrophoneSamples(tap: tap)
        for start: Int64 in [0, 481, 960, 1441, 3840, 4321] {
            sink.append(try SyntheticMacMicrophone.sample(start: start, frames: 480))
        }
        tap.finish()
        var sequences: [UInt32] = []
        try await tap.deliver(after: 0) { frame, _ in
            XCTAssertEqual(frame.data.count, 640)
            sequences.append(frame.sequence)
        }
        XCTAssertEqual(sequences, [1, 2, 5])
    }

    func testPendingVoiceDoesNotCrossCaptureGenerations() async throws {
        let input = SyntheticMacMicrophone()
        let source = ScreenMicrophoneCapture(input: input)
        defer { source.stop() }
        try await source.start(onPacket: { _ in XCTFail("Old capture") }, onFailure: { _ in XCTFail() })
        let old = try XCTUnwrap(input.sink)
        old.append(try SyntheticMacMicrophone.sample(level: -0.25))
        source.stop()
        let sent = expectation(description: "Fresh audio")
        try await source.start(onPacket: { frame in
            let pcm = try XCTUnwrap(ScreenMicrophonePCM.decode(frame.data))
            XCTAssertEqual(pcm.floatChannelData![0][160], 0.25, accuracy: 0.005)
            if frame.sequence == 1 { sent.fulfill() }
        }, onFailure: { _ in XCTFail() })
        old.append(try SyntheticMacMicrophone.sample(level: -0.5))
        input.sink?.append(try SyntheticMacMicrophone.sample())
        await fulfillment(of: [sent], timeout: 2)
    }
}

extension TransportTests {
    @MainActor
    func exerciseRegisteredMacMicrophone(viewer: Transport, host: Transport, screenID: UUID) async throws {
        guard #available(macOS 14.2, *) else { return }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: MacScreenSharingPreferences.receiveMicrophoneKey)
        let input = SyntheticMacMicrophone()
        let output = SyntheticMacMicrophoneOutput()
        let sender = ScreenMicrophoneSession(input: input)
        let receiver = ScreenMicrophoneSession(output: output)
        sender.bind(viewer, screenID: screenID, isHost: false, defaults: defaults) { true }
        receiver.bind(host, screenID: screenID, isHost: true, defaults: defaults) { true }
        defer { sender.unbind(); receiver.unbind() }
        XCTAssertEqual(sender.state, .off)
        XCTAssertEqual(input.requested, 0)
        sender.setEnabled(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while sender.state == .requesting && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sender.state, .active, sender.message ?? "No acceptance")
        let sink = try XCTUnwrap(input.sink)
        for n in 0...3 {
            sink.append(try SyntheticMacMicrophone.sample(start: Int64(n * 4800)))
            try await Task.sleep(for: .milliseconds(65))
        }
        while output.packets.count < 12 && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(receiver.state, .active)
        XCTAssertEqual(output.started, 1)
        XCTAssertGreaterThanOrEqual(output.packets.count, 12)
        let playout = try ScreenAudioPlayout(microphone: true)
        let now = ContinuousClock.now
        for packet in output.packets {
            let bytes = ScreenMicrophonePipe.encode(packet)
            playout.insert(try XCTUnwrap(ScreenMicrophonePipe.decode(bytes)), at: now)
        }
        let pcm = try XCTUnwrap(playout.next(scheduledFrames: 0, at: now + .milliseconds(200)))
        XCTAssertEqual(pcm.floatChannelData![0][160], 0.25, accuracy: 0.005)
        receiver.stop()
        while sender.state != .off && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sender.state, .off)
        XCTAssertNil(input.sink)
        XCTAssertEqual(output.stopped, 1)
        XCTAssertTrue(host.screenAudioRequested)
    }
}
