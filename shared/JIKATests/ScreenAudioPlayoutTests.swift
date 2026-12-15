import AVFoundation
import XCTest
@testable import JIKA

final class ScreenAudioPlayoutTests: XCTestCase {
    private let silence = Data([0xfc, 0xff, 0xfe])

    func testReordersBeforeDecodingAndRejectsDuplicatesAndExpiredPacketsAcrossWrap() {
        var jitter = ScreenAudioJitterBuffer()
        func insert(_ number: UInt32) {
            jitter.insert(ScreenAudioPacket(sequence: number, data: Data([UInt8(truncatingIfNeeded: number)])))
        }
        insert(0)
        insert(.max)
        insert(0)
        XCTAssertEqual(jitter.count, 2)
        XCTAssertEqual(jitter.take(), .packet(Data([255]), discontinuity: false))
        XCTAssertEqual(jitter.take(), .packet(Data([0]), discontinuity: false))
        insert(2)
        insert(1)
        insert(.max)
        XCTAssertEqual(jitter.take(), .packet(Data([1]), discontinuity: false))
        XCTAssertEqual(jitter.take(), .packet(Data([2]), discontinuity: false))
        insert(4)
        XCTAssertEqual(jitter.take(), .missing)
        insert(3)
        insert(4)
        XCTAssertEqual(jitter.count, 1)
        XCTAssertEqual(jitter.take(), .packet(Data([4]), discontinuity: false))
    }

    func testBoundsLongGapsAndRetainsTheNewestWindowOnOverflow() {
        var jitter = ScreenAudioJitterBuffer()
        func insert(_ number: UInt32) {
            jitter.insert(ScreenAudioPacket(sequence: number, data: Data([UInt8(truncatingIfNeeded: number)])))
        }
        insert(1)
        _ = jitter.take()
        insert(2)
        insert(3)
        insert(0x7fff_ffff)
        XCTAssertEqual(jitter.count, 1)
        XCTAssertEqual(jitter.take(), .packet(Data([255]), discontinuity: true))
        for i: UInt32 in 0..<200 { insert(0x8000_0000 + i) }
        XCTAssertEqual(ScreenAudioJitterBuffer.capacity, 110)
        XCTAssertEqual(jitter.count, ScreenAudioJitterBuffer.capacity)
        for index in (200 - ScreenAudioJitterBuffer.capacity)..<200 {
            XCTAssertEqual(jitter.take(), .packet(Data([UInt8(index)]),
                                                  discontinuity: index == 200 - ScreenAudioJitterBuffer.capacity))
        }
    }

    func testSteadyArrivalsStartAt200msAndStayAtNormalSpeed() throws {
        let playout = try ScreenAudioPlayout()
        let start = ContinuousClock.now
        for i in 0..<130 {
            let now = start + .milliseconds(i * 20)
            playout.insert(.init(sequence: UInt32(i), data: silence), at: now)
            if i < 10 {
                XCTAssertNil(playout.next(scheduledFrames: 0, at: now))
                if i == 9 {
                    XCTAssertEqual(playout.deadline, start + .milliseconds(200))
                    XCTAssertNil(playout.next(scheduledFrames: 0, at: start + .milliseconds(199)))
                }
            } else {
                let pcm = try XCTUnwrap(playout.next(scheduledFrames: i == 10 ? 0 : 960, at: now))
                if i > 10 { XCTAssertEqual(pcm.frameLength, 960) }
                XCTAssertNil(playout.deadline)
            }
        }
    }

    func testUnderrunRebuffersAndRejectsLatePacketsAcrossRestart() throws {
        let playout = try ScreenAudioPlayout()
        let now = ContinuousClock.now
        func insert(_ sequence: UInt32, _ ms: Int) {
            playout.insert(.init(sequence: sequence, data: silence), at: now + .milliseconds(ms))
        }
        func read(_ ms: Int) -> AVAudioPCMBuffer? {
            playout.next(scheduledFrames: 0, at: now + .milliseconds(ms))
        }
        for i in 0..<10 { insert(UInt32(i), i * 20) }
        for i in 0..<10 { XCTAssertNotNil(read(200 + i * 20)) }
        XCTAssertEqual(read(400)?.frameLength, 960)
        XCTAssertEqual(read(420)?.frameLength, 960)
        // Late copies of the two concealed packets cannot trigger a restart.
        insert(10, 425)
        insert(11, 426)
        XCTAssertEqual(playout.targetPackets, 10)
        insert(12, 430)
        XCTAssertNil(read(440))
        XCTAssertEqual(playout.targetPackets, 20)
        for i in 1..<14 { insert(UInt32(i + 12), 430 + i * 20) }
        XCTAssertNil(read(709))
        XCTAssertNotNil(read(710))
        XCTAssertEqual(read(730)?.frameLength, 960)
    }

    func testStaleStartupAndSuspendedRendererRequireFreshAudio() throws {
        let playout = try ScreenAudioPlayout()
        let now = ContinuousClock.now
        func insert(_ first: UInt32, count: Int, at ms: Int) {
            for i in 0..<count {
                playout.insert(.init(sequence: first + UInt32(i), data: silence), at: now + .milliseconds(ms))
            }
        }
        func read(_ ms: Int) -> AVAudioPCMBuffer? {
            playout.next(scheduledFrames: 0, at: now + .milliseconds(ms))
        }
        insert(1, count: 10, at: 0)
        XCTAssertNil(read(100))
        XCTAssertNil(read(500))
        XCTAssertNil(playout.deadline)
        insert(1, count: 10, at: 600)
        insert(11, count: 1, at: 600)
        XCTAssertNil(read(800))
        insert(11, count: 1, at: 950)
        insert(12, count: 10, at: 1100)
        XCTAssertNil(read(1100))
        XCTAssertNotNil(read(1300))
        insert(900_000, count: 3, at: 2000)
        XCTAssertNil(read(2200))
        insert(900_003, count: 7, at: 2200)
        XCTAssertNotNil(read(2200))
    }

    func testRunningDeadlineAllowsAReversalWithoutWaitingForever() throws {
        let playout = try ScreenAudioPlayout()
        let now = ContinuousClock.now
        for i: UInt32 in [1, 2, 4, 6, 7, 8, 9, 10, 11, 12, 13] {
            playout.insert(.init(sequence: i, data: silence), at: now - .milliseconds(200))
        }
        XCTAssertNil(playout.next(scheduledFrames: 0, at: now - .milliseconds(1)))
        XCTAssertNotNil(playout.next(scheduledFrames: 0, at: now))
        XCTAssertNotNil(playout.next(scheduledFrames: 840, at: now))
        XCTAssertNil(playout.next(scheduledFrames: 960, at: now + .milliseconds(20)))
        XCTAssertEqual(playout.deadline, now + .milliseconds(30))
        playout.insert(.init(sequence: 3, data: silence), at: now + .milliseconds(25))
        XCTAssertNotNil(playout.next(scheduledFrames: 720, at: now + .milliseconds(25)))
        XCTAssertNil(playout.deadline)
        XCTAssertNotNil(playout.next(scheduledFrames: 960, at: now + .milliseconds(40)))
        XCTAssertNil(playout.next(scheduledFrames: 960, at: now + .milliseconds(60)))
        XCTAssertNil(playout.next(scheduledFrames: 900, at: now + .milliseconds(65)))
        XCTAssertNotNil(playout.next(scheduledFrames: 500, at: now + .milliseconds(70)))
    }

    private func tone(_ packet: Int, inverted: Bool = false) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: ScreenAudioFormat.pcm, frameCapacity: 960))
        buffer.frameLength = 960
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<960 {
            let t = 2 * Double.pi * Double(packet * 960 + i) / 48_000
            channels[0][i] = Float(0.6 * sin(t * 440)) * (inverted ? -1 : 1)
            channels[1][i] = Float(0.4 * cos(t * 660)) * (inverted ? -1 : 1)
        }
        return buffer
    }

    private func samples(_ pcm: AVAudioPCMBuffer, _ channel: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: pcm.floatChannelData![channel], count: Int(pcm.frameLength)))
    }

    func testWaveformJoinsAcrossLossRecoveryDiscontinuityAndFadeToSilence() throws {
        var waveform = ScreenAudioWaveform()
        let first = try tone(0)
        waveform.receive(first, depth: 2, discontinuity: false)
        let missing = try XCTUnwrap(waveform.conceal())
        let recovery = try tone(2, inverted: true)
        waveform.receive(recovery, depth: 2, discontinuity: false)
        let jump = try tone(1234)
        waveform.receive(jump, depth: 2, discontinuity: true)
        let loss1 = try XCTUnwrap(waveform.conceal())
        let loss2 = try XCTUnwrap(waveform.conceal())
        XCTAssertNil(waveform.conceal())
        let resumed = try tone(9999)
        waveform.receive(resumed, depth: 2, discontinuity: true)
        for channel in 0..<2 {
            let joined = [first, missing, recovery, jump, loss1, loss2, resumed].flatMap { samples($0, channel) }
            XCTAssertEqual(joined.first, 0)
            XCTAssertEqual(samples(loss2, channel).last, 0)
            XCTAssertEqual(samples(resumed, channel).first, 0)
            XCTAssertGreaterThan(samples(missing, channel).map(abs).max()!, 0.3)
            let maxStep = zip(joined, joined.dropFirst()).map { abs($0 - $1) }.max()!
            XCTAssertLessThan(maxStep, 0.06)
        }
    }

    func testCatchUpPreservesStereoPitchThenReturnsToUnmodifiedSamples() throws {
        var waveform = ScreenAudioWaveform()
        var rendered = [[Float](), [Float]()]
        for n in 0..<100 {
            let pcm = try tone(n)
            waveform.receive(pcm, depth: 14, discontinuity: false)
            for channel in 0..<2 { rendered[channel] += samples(pcm, channel) }
        }
        let rate = 96_000 / Double(rendered[0].count)
        XCTAssertTrue((1.04...1.05).contains(rate))
        for channel in 0..<2 {
            let output = rendered[channel]
            let pairs = zip(output, output.dropFirst())
            let crossings = pairs.filter { $0 <= 0 && $1 > 0 }.count
            let pitch = Double(crossings) * 48_000 / Double(output.count)
            XCTAssertEqual(pitch, channel == 0 ? 440 : 660, accuracy: 1)
            XCTAssertLessThan(pairs.map { abs($0 - $1) }.max()!, 0.04)
        }
        for n in 100..<115 {
            let pcm = try tone(n)
            let original = samples(pcm, 0)
            waveform.receive(pcm, depth: 11, discontinuity: false)
            XCTAssertEqual(samples(pcm, 0), original)
        }
    }

    func testCatchUpStartsAtThirteenPacketsAndStopsAtEleven() throws {
        var waveform = ScreenAudioWaveform()
        func lengths(_ depth: Int) throws -> [AVAudioFrameCount] {
            try (0..<24).map {
                let pcm = try tone($0)
                waveform.receive(pcm, depth: depth, discontinuity: false)
                return pcm.frameLength
            }
        }
        XCTAssertTrue(try lengths(12).allSatisfy { $0 == 960 })
        XCTAssertTrue(try lengths(13).contains { $0 < 960 })
        XCTAssertTrue(try lengths(12).contains { $0 < 960 })
        XCTAssertTrue(try lengths(11).allSatisfy { $0 == 960 })
    }

    func testBurstDrainsWithSteadyInputWithoutDroppingTheQueue() throws {
        let playout = try ScreenAudioPlayout()
        let start = ContinuousClock.now
        var sent = 0
        var rendered = 0
        var lengths = [Int]()
        for _ in 0..<240 {
            let now = start + .microseconds(rendered * 1000 / 48)
            while sent < 17 + rendered / 960 {
                sent += 1
                playout.insert(.init(sequence: UInt32(sent), data: silence), at: now)
            }
            let pcm = try XCTUnwrap(playout.next(scheduledFrames: 960, at: now))
            lengths.append(Int(pcm.frameLength))
            rendered += Int(pcm.frameLength)
        }
        XCTAssertTrue(lengths.dropFirst().prefix(50).contains { $0 < 960 })
        XCTAssertTrue(lengths.suffix(30).allSatisfy { $0 == 960 })
        XCTAssertTrue((9...11).contains(sent - lengths.count))
    }

    func testStretchPreservesStereoPitchAndJoinsAcrossAnExpandedFrame() throws {
        var waveform = ScreenAudioWaveform()
        var rendered = [[Float](), [Float]()]
        for i in 0..<120 {
            let pcm = waveform.receive(try tone(i), depth: 12, discontinuity: false, target: 20, stretch: true)
            for channel in 0..<2 { rendered[channel] += samples(pcm, channel) }
        }
        XCTAssertEqual(Double(120 * 960) / Double(rendered[0].count), 0.96, accuracy: 0.005)
        for channel in 0..<2 {
            let output = rendered[channel]
            let pairs = zip(output, output.dropFirst())
            let crossings = pairs.filter { $0 <= 0 && $1 > 0 }.count
            XCTAssertEqual(Double(crossings) * 48_000 / Double(output.count), channel == 0 ? 440 : 660, accuracy: 1)
            XCTAssertLessThan(pairs.map { abs($0 - $1) }.max()!, 0.04)
        }
    }

    func testOneBurstCountsOnceAndRecoveryIsGradual() {
        var timing = ScreenAudioTiming()
        let now = ContinuousClock.now
        for n in 0..<100 { timing.disturbance(extra: 10, at: now + .milliseconds(n)) }
        XCTAssertEqual(timing.target, 20)
        timing.stableArrival(at: now + .seconds(10))
        XCTAssertEqual(timing.target, 20)
        timing.stableArrival(at: now + .seconds(11))
        XCTAssertEqual(timing.target, 18)
        timing.stableArrival(at: now + .seconds(11))
        XCTAssertEqual(timing.target, 18)
        for n in 12...26 { timing.disturbance(extra: 10, at: now + .seconds(n)) }
        XCTAssertEqual(timing.target, 100)
        XCTAssertEqual(timing.preroll, 14)
        for n in 36...90 { timing.stableArrival(at: now + .seconds(n)) }
        XCTAssertEqual(timing.target, 10)
    }

    // Consume the returned PCM at 48 kHz, including edits, with the scheduler's
    // 24 ms reserve. The queue is driven by arrival time, not by the output clock.
    private struct Playback {
        var started: Int?
        var peakTarget = 0
        var peakFrames = 0
        var finalFrames = 0
        var losses = 0
        var emptyFrames = 0
        var extended = 0
        var shortened = 0
        var finalTarget = 0
    }

    private func simulate(seconds: Int, delivery: (Int) -> Int?) throws -> Playback {
        let playout = try ScreenAudioPlayout()
        let base = ContinuousClock.now
        #if os(macOS)
        let source = try encodedTones(100).map(\.data)
        #else
        let source = [silence]
        #endif
        var arrivals = [Int: [ScreenAudioPacket]]()
        for i in 0..<(seconds * 50) {
            if let ms = delivery(i * 20) {
                arrivals[ms, default: []].append(.init(sequence: UInt32(i), data: source[i % source.count]))
            }
        }
        var result = Playback()
        var reserve = 0
        for ms in stride(from: 0, to: seconds * 1000, by: 5) {
            let now = base + .milliseconds(ms)
            if result.started != nil {
                result.emptyFrames += max(0, 240 - reserve)
                reserve = max(0, reserve - 240)
            }
            func fill() {
                while reserve < 1152, let pcm = playout.next(scheduledFrames: reserve, at: now) {
                    if result.started == nil { result.started = ms }
                    if playout.consecutiveLosses > 0 { result.losses += 1 }
                    if pcm.frameLength > 960 { result.extended += 1 }
                    if pcm.frameLength < 960 && pcm.frameLength != 840 { result.shortened += 1 }
                    reserve += Int(pcm.frameLength)
                }
            }
            for packet in arrivals[ms] ?? [] {
                playout.insert(packet, at: now)
                fill()
            }
            fill()
            result.finalFrames = playout.bufferedPackets * 960 + reserve
            result.peakFrames = max(result.peakFrames, result.finalFrames)
            result.peakTarget = max(result.peakTarget, playout.targetPackets)
        }
        result.finalTarget = playout.targetPackets
        return result
    }

    func testPermanentSingleLossDoesNotGrowDelayButLateRecoveryBuildsRealReserve() throws {
        let loss = try simulate(seconds: 6) { $0 == 2000 ? nil : $0 }
        XCTAssertEqual(loss.started, 200)
        XCTAssertEqual(loss.losses, 1)
        XCTAssertEqual(loss.peakTarget, 10)
        XCTAssertEqual(loss.extended, 0)
        let late = try simulate(seconds: 10) { ms in ms % 3000 == 2000 ? ms + 240 : ms }
        XCTAssertEqual(late.losses, 1)
        XCTAssertEqual(late.peakTarget, 15)
        XCTAssertGreaterThan(late.extended, 0)
        XCTAssertGreaterThan(late.finalFrames, 260 * 48)
        XCTAssertEqual(late.emptyFrames, 0)
    }

    func testRecurringStallsRefillThenReturnToSteadyPlayback() throws {
        let run = try simulate(seconds: 32) { ms in
            let offset = ms % 3000 - 1000
            return ms < 12_000 && (0..<300).contains(offset) ? ms - offset + 300 : ms
        }
        XCTAssertEqual(run.started, 200)
        XCTAssertEqual(run.losses, 2)
        XCTAssertLessThan(run.emptyFrames, 100 * 48)
        XCTAssertGreaterThanOrEqual(run.peakTarget, 20)
        XCTAssertGreaterThan(run.peakFrames, 350 * 48)
        XCTAssertGreaterThan(run.extended, 0)
        XCTAssertGreaterThan(run.shortened, 0)
        XCTAssertEqual(run.finalTarget, 10)
        XCTAssertTrue((180 * 48...240 * 48).contains(run.finalFrames))
    }

    func testIncreasingStallsReachTwoSecondReserveWithoutUnboundedQueue() throws {
        let stalls = [300, 520, 720, 920, 1120, 1320, 1520, 1720, 1920, 2060, 2060, 2060]
        let run = try simulate(seconds: 54) { ms in
            guard (2000..<50_000).contains(ms) else { return ms }
            let offset = (ms - 2000) % 4000
            return ms + max(0, stalls[(ms - 2000) / 4000] - offset)
        }
        XCTAssertEqual(run.peakTarget, 100)
        XCTAssertGreaterThan(run.finalFrames, 1900 * 48)
        XCTAssertLessThanOrEqual(run.peakFrames, 2250 * 48)
    }

    func testLongPauseDiscardsOldBurstAndResetsAdaptiveHistory() throws {
        let playout = try ScreenAudioPlayout()
        let base = ContinuousClock.now
        func insert(_ i: Int, _ ms: Int) {
            playout.insert(.init(sequence: UInt32(i), data: silence), at: base + .milliseconds(ms))
        }
        func read(_ ms: Int) -> AVAudioPCMBuffer? {
            playout.next(scheduledFrames: 0, at: base + .milliseconds(ms))
        }
        for i in 0..<10 { insert(i, i * 20) }
        for i in 0..<12 { XCTAssertNotNil(read(200 + i * 20)) }
        insert(12, 500)
        XCTAssertEqual(playout.targetPackets, 20)
        for i in 13...150 {
            insert(i, 3500)
            XCTAssertNil(read(3500))
        }
        XCTAssertEqual(playout.targetPackets, 10)
        XCTAssertEqual(playout.bufferedPackets, 11)
        XCTAssertNil(read(3699))
        XCTAssertNotNil(read(3700))
        insert(80, 3700)
        XCTAssertEqual(playout.bufferedPackets, 10)
    }

    #if os(macOS)
    private func encodedTones(_ count: Int) throws -> [ScreenAudioPacket] {
        let encoder = try ScreenSystemAudioEncoder(inputFormat: ScreenAudioFormat.pcm)
        var packets = [ScreenAudioPacket]()
        for i in 0..<count {
            let pcm = try tone(i)
            try encoder.append(UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList), frames: 960) {
                packets.append(.init(sequence: UInt32(i + 1), data: $0))
            }
        }
        XCTAssertEqual(packets.count, count)
        return packets
    }

    func testDelayedAndReorderedOpusMatchesOnTimeStereoSamples() throws {
        let packets = try encodedTones(80)
        let reference = try ScreenAudioPlayout()
        let delayed = try ScreenAudioPlayout()
        let start = ContinuousClock.now
        for ms in stride(from: 0, through: 1780, by: 10) {
            let now = start + .milliseconds(ms)
            let i = ms / 20
            if ms.isMultiple(of: 20), i < packets.count {
                reference.insert(packets[i], at: now)
                if i != 15 && !(35...42).contains(i) { delayed.insert(packets[i], at: now) }
            }
            if ms == 400 { delayed.insert(packets[15], at: now) } // 100 ms late
            if ms == 850 {
                // A 150 ms stall, followed by a reversed burst and a duplicate.
                for n in (35...42).reversed() { delayed.insert(packets[n], at: now) }
                delayed.insert(packets[36], at: now)
            }
            guard ms.isMultiple(of: 20), ms >= 200 else { continue }
            let expected = try XCTUnwrap(reference.next(scheduledFrames: 0, at: now))
            let actual = try XCTUnwrap(delayed.next(scheduledFrames: 0, at: now))
            for channel in 0..<2 {
                XCTAssertEqual(samples(actual, channel), samples(expected, channel))
            }
        }
    }

    func testOfflineStretchKeepsNextBufferScheduledBetweenBursts() async throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: ScreenAudioFormat.pcm)
        try engine.enableManualRenderingMode(.offline, format: ScreenAudioFormat.pcm, maximumFrameCount: 480)
        try engine.start()
        defer { engine.stop() }
        let scheduler = try ScreenAudioScheduler(player: player)
        defer { scheduler.stop() }
        let packets = try encodedTones(150)
        let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: ScreenAudioFormat.pcm, frameCapacity: 480))
        var audio = [Float]()
        var sent = 0
        // Deliver one packet after concealment to trigger stretching, then
        // feed in 120 ms batches. Between arrivals only render callbacks refill.
        for ms in stride(from: 0, to: 2400, by: 10) {
            if ms < 600 || ms.isMultiple(of: 120) {
                while sent < 11 + ms / 20 {
                    if sent != 15 { scheduler.enqueue(packets[sent]) }
                    sent += 1
                }
            }
            if ms == 360 { scheduler.enqueue(packets[15]) }
            try await Task.sleep(for: .milliseconds(10))
            XCTAssertEqual(try engine.renderOffline(480, to: out), .success)
            audio += samples(out, 0)
        }
        let signal = audio.dropFirst(600 * 48)
        XCTAssertLessThan(zip(signal, signal.dropFirst()).map { abs($0 - $1) }.max()!, 0.09)
        for i in stride(from: signal.startIndex, to: signal.endIndex - 120, by: 120) {
            XCTAssertGreaterThan(signal[i..<(i + 120)].map(abs).max()!, 0.12)
        }
    }

    func testOfflinePlayerStopsRestartsAndRendersAcrossPacketBoundaries() async throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: ScreenAudioFormat.pcm)
        try engine.enableManualRenderingMode(.offline, format: ScreenAudioFormat.pcm, maximumFrameCount: 1024)
        try engine.start()
        defer { engine.stop() }

        let old = try ScreenAudioScheduler(player: player)
        for i: UInt32 in 90..<100 { old.enqueue(.init(sequence: i, data: silence)) }
        old.stop()
        old.enqueue(.init(sequence: 100, data: silence))
        try await Task.sleep(for: .milliseconds(230))
        XCTAssertFalse(player.isPlaying)

        let scheduler = try ScreenAudioScheduler(player: player)
        defer { scheduler.stop() }
        var packets = try encodedTones(60)
        packets.swapAt(0, 1)
        packets.swapAt(14, 15)
        let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: ScreenAudioFormat.pcm, frameCapacity: 1024))
        var sent = 0
        var audio = [Float]()
        // One output slice crosses packet boundaries. Allow the real completion
        // queue to refill, including after a deliberate loss during catch-up.
        for _ in 0..<34 {
            while sent < 16 + audio.count / 960 {
                if sent != 20 { scheduler.enqueue(packets[sent]) }
                sent += 1
            }
            try await Task.sleep(for: .milliseconds(22))
            XCTAssertEqual(try engine.renderOffline(1024, to: out), .success)
            audio += samples(out, 0)
        }
        let signal = audio.dropFirst(3 * 960)
        XCTAssertLessThan(zip(signal, signal.dropFirst()).map { abs($0 - $1) }.max()!, 0.09)
        for index in stride(from: signal.startIndex, to: signal.endIndex - 240, by: 240) {
            XCTAssertGreaterThan(signal[index..<(index + 240)].map(abs).max()!, 0.12)
        }
    }
    #endif
}
