#if os(iOS)
import AVFoundation
import XCTest
@testable import JIKA

final class ScreenMicrophoneCaptureTests: XCTestCase {
    private func buffer(_ frames: AVAudioFrameCount, value: Float = 0.25) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(frames) { channel[index] = value }
        return buffer
    }

    func testEvictedTapBuffersAdvanceClockInPacketsNotCallbacks() async throws {
        let tap = ScreenMicrophoneTap()
        let halfPacket = try buffer(160)
        // Six 10 ms callbacks are evicted. Their three packet numbers must be skipped.
        for _ in 0..<18 { tap.yield(halfPacket, at: nil) }
        tap.finish()
        var sequences: [UInt32] = []
        try await tap.deliver(after: 0) { packet, _ in
            XCTAssertEqual(packet.data.count, 640)
            sequences.append(packet.sequence)
        }
        XCTAssertEqual(sequences, [4, 5, 6, 7, 8, 9])
    }

    func testHardwareGapDropsPartialSpeechAndAdvancesSequence() async throws {
        let tap = ScreenMicrophoneTap()
        tap.yield(try buffer(480), at: AVAudioTime(sampleTime: 0, atRate: 16_000))
        tap.yield(try buffer(320, value: -0.25), at: AVAudioTime(sampleTime: 960, atRate: 16_000))
        tap.finish()
        var packets: [ScreenAudioPacket] = []
        try await tap.deliver(after: 0) { packet, _ in packets.append(packet) }
        XCTAssertEqual(packets.map(\.sequence), [1, 4])
        // Every sample after the gap comes from the new, negative buffer.
        let last = try XCTUnwrap(packets.last).data
        XCTAssertTrue(stride(from: 1, to: last.count, by: 2).allSatisfy { last[$0] & 0x80 != 0 })
    }

    func testStaleSpeechIsDroppedAndRestartedTapContinuesAcrossWrap() async throws {
        let tap = ScreenMicrophoneTap()
        let doublePacket = try buffer(640)
        tap.yield(doublePacket, at: nil, now: ContinuousClock.now - .seconds(2))
        tap.yield(doublePacket, at: nil)
        tap.finish()
        var sequences: [UInt32] = []
        try await tap.deliver(after: UInt32.max - 2) { packet, _ in sequences.append(packet.sequence) }
        XCTAssertEqual(sequences, [0, 1])

        let restarted = ScreenMicrophoneTap()
        restarted.yield(doublePacket, at: nil)
        restarted.finish()
        try await restarted.deliver(after: XCTUnwrap(sequences.last)) { packet, _ in sequences.append(packet.sequence) }
        XCTAssertEqual(sequences, [0, 1, 2, 3])
    }

    func testStoppingMidBufferDiscardsAllRemainingSpeech() async throws {
        let tap = ScreenMicrophoneTap()
        let fourPackets = try buffer(1_280)
        tap.yield(fourPackets, at: nil)
        tap.yield(fourPackets, at: nil)
        tap.finish()
        let task = Task {
            var sequences: [UInt32] = []
            do {
                try await tap.deliver(after: 0) { packet, _ in
                    sequences.append(packet.sequence)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            } catch is CancellationError {}
            return sequences
        }
        let delivered = try await task.value
        XCTAssertEqual(delivered, [1])
    }

    func testHardwareRatesProduceFixedLittleEndianMonoFrames() throws {
        for sampleRate in [16_000, 44_100, 48_000] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1))
            let packetizer = try ScreenMicrophonePacketizer(source: format)
            var offset = 0
            var packets: [Data] = []
            while offset < sampleRate / 5 {
                let count = min(353, sampleRate / 5 - offset)
                let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
                input.frameLength = input.frameCapacity
                let channel = try XCTUnwrap(input.floatChannelData)[0]
                for index in 0..<count { channel[index] = 0.25 }
                packets += try packetizer.packets(for: input)
                offset += count
            }
            // The sample-rate converter can retain a short filter tail.
            XCTAssertTrue((9...10).contains(packets.count))
            for packet in packets { XCTAssertEqual(packet.count, 640) }
            let packet = try XCTUnwrap(packets.last)
            let sample = Int16(bitPattern: UInt16(packet[200]) | (UInt16(packet[201]) << 8))
            XCTAssertEqual(Double(sample), 8_192, accuracy: 8)
        }
    }

    @MainActor
    func testDeniedPermissionNeverStartsAnEngineOrDeliversSamples() async {
        var requests = 0
        let source = ScreenMicrophoneCapture(requestPermission: { requests += 1; return false })
        XCTAssertEqual(requests, 0)
        do {
            try await source.start(onPacket: { _ in XCTFail("Unexpected audio") },
                                   onFailure: { _ in XCTFail("Setup errors are thrown directly") })
            XCTFail("Recording requires permission")
        } catch {
            XCTAssertEqual(error as? ScreenMicrophoneCapture.Failure, .permissionDenied)
        }
        XCTAssertEqual(requests, 1)
        XCTAssertNil(ScreenMicrophoneCapture.playbackEngine)
    }

    @MainActor
    func testDictationBlocksRecordingBeforeAskingPermission() async {
        let id = UUID()
        ScreenMicrophoneCapture.beginDictation(id)
        defer { ScreenMicrophoneCapture.endDictation(id) }
        let source = ScreenMicrophoneCapture(requestPermission: { XCTFail("Unexpected permission request"); return false })
        do {
            try await source.start(onPacket: { _ in XCTFail("Unexpected audio") }, onFailure: { _ in })
            XCTFail("Dictation owns the microphone")
        } catch {
            XCTAssertEqual(error as? ScreenMicrophoneCapture.Failure, .busy)
        }
        XCTAssertNil(ScreenMicrophoneCapture.playbackEngine)
    }

    @MainActor
    func testTurningOffWhilePermissionPendingCannotStartRecording() async {
        var reply: CheckedContinuation<Bool, Never>?
        let source = ScreenMicrophoneCapture(requestPermission: {
            await withCheckedContinuation { reply = $0 }
        })
        let start = Task {
            try await source.start(onPacket: { _ in XCTFail("Unexpected audio") }, onFailure: { _ in })
        }
        while reply == nil { await Task.yield() }
        source.stop()
        reply?.resume(returning: true)
        do {
            try await start.value
            XCTFail("Cancelled request started recording")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertNil(ScreenMicrophoneCapture.playbackEngine)
    }

    @MainActor
    func testListeningBeforeAndAfterDuplexStartsKeepsOfflineGraphRunning() throws {
        let packet = ScreenAudioPacket(sequence: 1, data: Data([0xfc, 0xff, 0xfe]))
        let listener = ScreenSystemAudioPlayer()
        let laterListener = ScreenSystemAudioPlayer()
        defer { listener.stop(); laterListener.stop() }
        // One silence packet cannot pass the playback preroll. No input device is used.
        try listener.play(packet)
        ScreenAudioPlaybackSession.resetPlaybackEngines()
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: ScreenAudioFormat.pcm, maximumFrameCount: 960)
        ScreenAudioPlaybackSession.prepareDuplexPlayback(on: engine)
        defer { ScreenAudioPlaybackSession.endDuplexPlayback(on: engine); engine.stop() }
        let nodes = engine.attachedNodes
        try engine.start()
        try listener.play(packet)
        try laterListener.play(packet)
        XCTAssertEqual(engine.attachedNodes, nodes)
        listener.stop()
        laterListener.stop()
        XCTAssertTrue(engine.isRunning)
        try laterListener.play(packet)
        XCTAssertEqual(engine.attachedNodes, nodes)
        XCTAssertTrue(engine.isRunning)
    }

    @MainActor
    func testTransientFormatRetriesButBusyAndCancellationStopImmediately() async throws {
        var attempts = 0
        try await ScreenMicrophoneRouteRecovery.startWhenRouteIsReady {
            attempts += 1
            if attempts == 1 { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported)) }
        }
        XCTAssertEqual(attempts, 2)
        do {
            try await ScreenMicrophoneRouteRecovery.startWhenRouteIsReady {
                attempts += 1
                throw ScreenMicrophoneCapture.Failure.busy
            }
            XCTFail("Busy must be reported")
        } catch { XCTAssertEqual(error as? ScreenMicrophoneCapture.Failure, .busy) }
        XCTAssertEqual(attempts, 3)
        let recovery = ScreenMicrophoneRouteRecovery()
        recovery.schedule(restore: { XCTFail("Restarted after user stopped sharing") },
                          failed: { XCTFail("A cancelled recovery must be silent") })
        recovery.cancel()
        try await Task.sleep(for: .milliseconds(180))
    }

    @MainActor
    func testStoppedEngineCoalescesFormatNotificationsAndBoundsRetries() async throws {
        let recovery = ScreenMicrophoneRouteRecovery()
        let failed = expectation(description: "Configuration failure is actionable")
        var attempts = 0
        recovery.schedule(restore: {
            attempts += 1
            throw ScreenMicrophoneCapture.Failure.unavailable
        }, failed: { failed.fulfill() })
        recovery.schedule(restore: { XCTFail("Duplicate notification restarted I/O") },
                          failed: { XCTFail("Duplicate error") })
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertEqual(attempts, 3)
    }
}
#endif
