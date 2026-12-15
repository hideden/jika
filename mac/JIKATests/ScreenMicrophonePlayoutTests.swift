import AVFoundation
import XCTest
@testable import JIKA

final class ScreenMicrophonePlayoutTests: XCTestCase {
    private let packetFrames = 320   // 20 ms at 16 kHz

    private func packet(_ sequence: Int, level: Int16 = 8192) -> ScreenAudioPacket {
        let samples = [Int16](repeating: level.littleEndian, count: packetFrames)
        return ScreenAudioPacket(sequence: UInt32(sequence), data: samples.withUnsafeBytes { Data($0) })
    }

    private func samples(_ pcm: AVAudioPCMBuffer) throws -> [Float] {
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
    }

    func testReorderedVoiceWinsBeforeDeadlineAndDuplicateCannotReplaceIt() throws {
        let playout = try ScreenAudioPlayout(microphone: true)
        let start = ContinuousClock.now
        for i in 0...11 where i != 2 {
            playout.insert(packet(i), at: start)
        }
        XCTAssertNil(playout.next(scheduledFrames: 0, at: start + .milliseconds(199)))
        let first = try XCTUnwrap(playout.next(scheduledFrames: 0, at: start + .milliseconds(200)))
        XCTAssertEqual(first.format.sampleRate, 16_000)
        XCTAssertEqual(first.format.channelCount, 1)
        XCTAssertEqual(first.frameLength, 320)
        XCTAssertNotNil(playout.next(scheduledFrames: 320, at: start + .milliseconds(220)))
        let gap = start + .milliseconds(240)
        XCTAssertNil(playout.next(scheduledFrames: 320, at: gap))
        XCTAssertEqual(playout.deadline, gap + .milliseconds(10))
        let arrival = gap + .milliseconds(5)
        playout.insert(packet(2, level: -16384), at: arrival)
        playout.insert(packet(2), at: arrival)
        let reordered = try XCTUnwrap(playout.next(scheduledFrames: 240, at: arrival))
        XCTAssertEqual(try samples(reordered).last, -0.5)
        XCTAssertEqual(playout.consecutiveLosses, 0)
        playout.insert(packet(2), at: arrival)
        XCTAssertEqual(playout.bufferedPackets, 9)
        XCTAssertEqual(playout.targetPackets, 10)
    }

    func testSinglePermanentLossBridgesToRealVoiceAndTwoLossesFadeToSilence() throws {
        let playout = try ScreenAudioPlayout(microphone: true)
        let start = ContinuousClock.now
        for i in 0...10 where i != 5 {
            playout.insert(packet(i, level: i > 5 ? -8192 : 8192), at: start)
        }
        func read(_ index: Int) throws -> [Float] {
            let now = start + .milliseconds(200 + index * 20)
            return try samples(XCTUnwrap(playout.next(scheduledFrames: 0, at: now)))
        }
        for i in 0..<5 { _ = try read(i) }
        let bridge = try read(5)
        XCTAssertEqual(bridge.count, packetFrames)
        XCTAssertEqual(bridge.first, 0.25)
        XCTAssertGreaterThan(try XCTUnwrap(bridge.last), 0)
        XCTAssertEqual(playout.consecutiveLosses, 1)
        let resumed = try read(6)
        XCTAssertEqual(try XCTUnwrap(resumed.first), try XCTUnwrap(bridge.last), accuracy: 0.00001)
        XCTAssertEqual(resumed.last, -0.25)
        XCTAssertEqual(playout.consecutiveLosses, 0)
        XCTAssertEqual(playout.targetPackets, 10)

        for i in 7...10 { _ = try read(i) }
        let fade = try read(11) + read(12)
        XCTAssertEqual(fade.first, -0.25)
        XCTAssertEqual(try XCTUnwrap(fade.last), 0, accuracy: 0.00001)
        XCTAssertTrue(zip(fade, fade.dropFirst()).allSatisfy { $0 <= $1 + 0.00001 })
        XCTAssertNil(playout.next(scheduledFrames: 0, at: start + .milliseconds(460)))
    }

    func testVoiceArrivingAfterConcealmentIncreasesDelayOnceAndIsNeverReplayed() throws {
        let playout = try ScreenAudioPlayout(microphone: true)
        let start = ContinuousClock.now
        for i in 0...10 where i != 1 { playout.insert(packet(i), at: start) }
        XCTAssertNotNil(playout.next(scheduledFrames: 0, at: start + .milliseconds(200)))
        XCTAssertNotNil(playout.next(scheduledFrames: 0, at: start + .milliseconds(220)))
        XCTAssertEqual(playout.consecutiveLosses, 1)
        XCTAssertEqual(playout.targetPackets, 10)
        for ms in [225, 230] {
            playout.insert(packet(1, level: -8192), at: start + .milliseconds(ms))
        }
        XCTAssertEqual(playout.targetPackets, 15)
        XCTAssertEqual(playout.bufferedPackets, 9)
        let resumed = try XCTUnwrap(playout.next(scheduledFrames: 0, at: start + .milliseconds(240)))
        XCTAssertEqual(try samples(resumed).last, 0.25)
    }

    private struct Trace {
        var peakTarget = 0
        var finalTarget = 0
        var peakFrames = 0
        var finalFrames = 0
        var concealed = 0
        var stretched = 0
        var shortened = 0
        var missingFrames = 0
        var fixedQueueMissingFrames = 0
    }

    // Advance the renderer by 5 ms independently of the delivery clock. Count real
    // queued samples, including length edits, rather than just the requested delay.
    private func simulate(seconds: Int, delivery: (Int) -> Int) throws -> Trace {
        let playout = try ScreenAudioPlayout(microphone: true)
        let start = ContinuousClock.now
        let tone = (0..<packetFrames).map { i in
            Int16(8192 * sin(2 * Double.pi * Double(i) / 64)).littleEndian
        }
        let data = tone.withUnsafeBytes { Data($0) }
        var arrivals = [Int: [ScreenAudioPacket]]()
        for i in 0..<(seconds * 50) {
            arrivals[delivery(i * 20), default: []].append(.init(sequence: UInt32(i), data: data))
        }
        var trace = Trace()
        var scheduled = 0
        var fixedQueue = 0
        for ms in stride(from: 0, to: seconds * 1000, by: 5) {
            let now = start + .milliseconds(ms)
            // Compare under identical arrivals against the previous five-slot
            // renderer. Exclude the initial 200 ms preroll from both clocks.
            if ms > 200 {
                trace.missingFrames += max(0, 80 - scheduled)
                trace.fixedQueueMissingFrames += max(0, 80 - fixedQueue)
            }
            fixedQueue = max(0, fixedQueue - 80)
            scheduled = max(0, scheduled - 80)
            func fill() {
                while scheduled < 384, let pcm = playout.next(scheduledFrames: scheduled, at: now) {
                    let frames = Int(pcm.frameLength)
                    if playout.consecutiveLosses > 0 { trace.concealed += 1 }
                    if frames > packetFrames { trace.stretched += 1 }
                    if frames < packetFrames { trace.shortened += 1 }
                    scheduled += frames
                }
            }
            for packet in arrivals[ms] ?? [] {
                if fixedQueue <= 4 * packetFrames { fixedQueue += packetFrames }
                playout.insert(packet, at: now)
                fill()
            }
            fill()
            trace.finalFrames = playout.bufferedPackets * packetFrames + scheduled
            trace.peakFrames = max(trace.peakFrames, trace.finalFrames)
            trace.peakTarget = max(trace.peakTarget, playout.targetPackets)
        }
        trace.finalTarget = playout.targetPackets
        return trace
    }

    func testRepeatedBurstsBuildAReserveAndStableDeliveryCatchesUp() throws {
        let trace = try simulate(seconds: 32) { ms in
            let offset = ms % 3000 - 1000
            return ms < 12_000 && (0..<300).contains(offset) ? ms - offset + 300 : ms
        }
        XCTAssertEqual(trace.concealed, 2)
        XCTAssertLessThan(trace.missingFrames, trace.fixedQueueMissingFrames / 4)
        print("Synthetic voice, four 300 ms stalls: unfilled frames at 16 kHz, fixed=\(trace.fixedQueueMissingFrames), adaptive=\(trace.missingFrames), peak reserve=\(trace.peakFrames), final reserve=\(trace.finalFrames)")
        XCTAssertGreaterThanOrEqual(trace.peakTarget, 20)
        XCTAssertGreaterThan(trace.peakFrames, 350 * 16)
        XCTAssertGreaterThan(trace.stretched, 0)
        XCTAssertGreaterThan(trace.shortened, 0)
        XCTAssertEqual(trace.finalTarget, 10)
        XCTAssertTrue((180 * 16...240 * 16).contains(trace.finalFrames))
    }

    func testTimeEditsPreserveThePeriodOfAMonoTone() throws {
        let cycle = (0..<64).map { Int16(8192 * sin(2 * Double.pi * Double($0) / 64)) }
        let tone = (0..<packetFrames).map { cycle[$0 % cycle.count].littleEndian }
        let data = tone.withUnsafeBytes { Data($0) }
        var waveform = ScreenAudioWaveform(format: ScreenMicrophonePCM.format)
        var lengths = Set<Int>()
        for index in 0..<40 {
            let pcm = try XCTUnwrap(ScreenMicrophonePCM.decode(data))
            let output = waveform.receive(pcm, depth: index < 20 ? 10 : 25, discontinuity: false,
                                          target: 20, stretch: index < 20)
            let values = try samples(output)
            lengths.insert(values.count)
            for i in values.indices where index != 0 || i >= 80 {
                XCTAssertEqual(values[i], Float(cycle[i % 64]) / 32768, accuracy: 0.0001)
            }
        }
        XCTAssertEqual(lengths, [256, 320, 384])
    }

    func testEscalatingStallsCapTargetAtTwoSeconds() throws {
        let stalls = [300, 520, 720, 920, 1120, 1320, 1520, 1720, 1920, 2060, 2060, 2060]
        let trace = try simulate(seconds: 54) { ms in
            guard (2000..<50_000).contains(ms) else { return ms }
            let offset = ms - 2000
            return ms + max(0, stalls[offset / 4000] - offset % 4000)
        }
        XCTAssertEqual(trace.peakTarget, 100)
        XCTAssertGreaterThan(trace.finalFrames, 1900 * 16)
        // The jitter queue includes a ten-packet reorder margin above the target.
        XCTAssertLessThanOrEqual(trace.peakFrames, 2250 * 16)
    }

    func testLongPauseDiscardsOldVoiceAndRequiresFreshPreroll() throws {
        let playout = try ScreenAudioPlayout(microphone: true)
        let start = ContinuousClock.now
        for i in 0...10 { playout.insert(packet(i), at: start) }
        XCTAssertNotNil(playout.next(scheduledFrames: 0, at: start + .milliseconds(200)))
        let resumed = start + .seconds(3)
        for i in 11..<140 { playout.insert(packet(i), at: resumed) }
        for i in 140...150 { playout.insert(packet(i, level: -8192), at: resumed) }
        XCTAssertEqual(playout.bufferedPackets, 11)
        XCTAssertNil(playout.next(scheduledFrames: 0, at: resumed + .milliseconds(199)))
        let pcm = try XCTUnwrap(playout.next(scheduledFrames: 0, at: resumed + .milliseconds(200)))
        let output = try samples(pcm)
        XCTAssertEqual(output.first, 0)
        XCTAssertEqual(output.last, -0.25)
        playout.insert(packet(10), at: resumed + .milliseconds(201))
        XCTAssertEqual(playout.bufferedPackets, 10)
    }

    func testOfflineSchedulerRendersPCMThenStopsWithoutQueuedVoice() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 320)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        defer { engine.stop() }
        let scheduler = try ScreenAudioScheduler(player: player, microphone: true)
        defer { scheduler.stop() }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        for i in 0...12 { scheduler.enqueue(packet(i)) }
        let timeout = ContinuousClock.now + .seconds(2)
        while !player.isPlaying && ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(try engine.renderOffline(320, to: output), .success)
        XCTAssertEqual(try XCTUnwrap(samples(output).last), 0.25, accuracy: 0.001)
        scheduler.stop()
        for i in 13...25 { scheduler.enqueue(packet(i)) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(player.isPlaying)
        for _ in 0..<3 {
            XCTAssertEqual(try engine.renderOffline(320, to: output), .success)
            XCTAssertTrue(try samples(output).allSatisfy { $0 == 0 })
        }
    }
}
