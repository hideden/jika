import Accelerate
import AVFoundation

// All depths include 20 ms v1 packets. A single late burst is one incident,
// even when several concealed sequence numbers turn up together.
struct ScreenAudioTiming {
    static let minimum = 10
    static let maximum = 100
    static let capacity = maximum + 10
    static let stale = Duration.milliseconds(capacity * 20)
    private(set) var target = minimum
    private var lastIncrease: ContinuousClock.Instant?
    private var decreaseAfter: ContinuousClock.Instant?
    private var lowSince: ContinuousClock.Instant?

    // On an underrun, refill only the first part in silence (at most 280 ms
    // with steady arrivals). Build the rest while playing.
    var preroll: Int { min(target, Self.minimum + 4) }

    mutating func disturbance(extra: Int, at now: ContinuousClock.Instant) {
        decreaseAfter = now + .seconds(10)
        guard extra > 0, lastIncrease.map({ now - $0 >= .seconds(1) }) ?? true else { return }
        target = min(Self.maximum, target + extra)
        lastIncrease = now
    }

    mutating func stableArrival(at now: ContinuousClock.Instant) {
        guard target > Self.minimum, let decreaseAfter, now >= decreaseAfter else { return }
        target = max(Self.minimum, target - 2)
        self.decreaseAfter = now + .seconds(1)
    }

    mutating func shouldStretch(depth: Int, at now: ContinuousClock.Instant) -> Bool {
        guard target > Self.minimum, depth <= target else { lowSince = nil; return false }
        // Ignore ordinary fluctuations within a burst. A higher target alone
        // cannot create a reserve when the sender and receiver run at 1x.
        if let lowSince { return now - lowSince >= .milliseconds(300) }
        lowSince = now
        return false
    }
}

/// The v1 sequence is a wrapping 20 ms clock. Hold compressed frames so Opus always
/// sees them in playout order. Only the render deadline commits a missing frame.
struct ScreenAudioJitterBuffer {
    static let capacity = ScreenAudioTiming.capacity
    private var pending: [ScreenAudioPacket] = []
    private(set) var next: UInt32?

    var count: Int { pending.count }
    var hasGap: Bool { pending.first?.sequence != next }
    var newestSequence: UInt32? { pending.last?.sequence }
    func hasFullStart(_ span: Int) -> Bool {
        return count > span && pending[span].sequence == pending[0].sequence &+ UInt32(span)
    }

    private static func distance(_ sequence: UInt32, from reference: UInt32) -> Int32 {
        Int32(bitPattern: sequence &- reference)
    }

    @discardableResult
    mutating func insert(_ packet: ScreenAudioPacket, capacity: Int = Self.capacity) -> Bool {
        if let next, Self.distance(packet.sequence, from: next) < 0 { return false }
        if let newest = pending.last?.sequence {
            let delta = Self.distance(packet.sequence, from: newest)
            guard delta > -capacity else { return false }
            if delta >= capacity {
                pending.removeAll(keepingCapacity: true)
            } else if delta > 0 {
                // Only evict the expired prefix, even on overflow. Never walk a gap.
                pending.removeAll { Self.distance(packet.sequence, from: $0.sequence) >= capacity }
            }
        }
        let index = pending.firstIndex { Self.distance($0.sequence, from: packet.sequence) >= 0 } ?? count
        if index < count && pending[index].sequence == packet.sequence { return false }
        pending.insert(packet, at: index)
        return true
    }

    enum Step: Equatable {
        case packet(Data, discontinuity: Bool)
        case missing
        case wait
    }

    mutating func expire() {
        if let last = pending.last { next = last.sequence &+ 1 }
        pending.removeAll()
    }

    mutating func take(resuming: Bool = false) -> Step {
        guard let expected = next ?? pending.first?.sequence else { return .wait }
        if let first = pending.first {
            let gap = first.sequence &- expected
            // Long gaps are discontinuities, not requests to synthesize seconds of sound.
            if gap == 0 || gap > 2 || resuming {
                next = first.sequence &+ 1
                pending.removeFirst()
                return .packet(first.data, discontinuity: gap != 0)
            }
        }
        next = expected &+ 1
        return .missing
    }
}

/// Same splice position on both channels. Find a similar stretch of waveform,
/// then overlap-add there instead of resampling (which would change the pitch).
struct ScreenAudioWaveform {
    private let frames: Int
    private let overlap: Int
    private let channels: Int

    init(format: AVAudioFormat = ScreenAudioFormat.pcm) {
        frames = Int(format.sampleRate) / 50
        overlap = frames / 4 // 5 ms
        channels = Int(format.channelCount)
    }
    private var adjustment = 0
    private var catchingUp = false
    private var history: AVAudioPCMBuffer?
    private var period = 0
    private(set) var losses = 0

    // Compare the last 5 ms of a window with a copy shifted backwards. A small
    // preference for shorter matches keeps edits local on periodic material.
    private func match(_ pcm: AVAudioPCMBuffer) -> Int {
        let samples = pcm.floatChannelData!
        let end = Int(pcm.frameLength) - overlap
        var best = Float.infinity
        var period = frames / 10
        // Search 2–10 ms at either 16 kHz mono or 48 kHz stereo.
        for lag in period...min(frames / 2, end) {
            var error: Float = 0
            for channel in 0..<channels {
                let tail = samples[channel] + end
                var squared: Float = 0
                vDSP_distancesq(tail, 1, tail - lag, 1, &squared, vDSP_Length(overlap))
                error += squared
            }
            let cost = error * (1 + Float(lag) / Float(frames * 5 / 4))
            if cost < best {
                best = cost
                period = lag
            }
        }
        return period
    }

    private mutating func adjust(_ pcm: AVAudioPCMBuffer, depth: Int, target: Int,
                                 stretch: Bool) -> AVAudioPCMBuffer {
        if depth >= target + 3 { catchingUp = true }
        if depth <= target + 1 { catchingUp = false }
        // Accumulate ~2.5/4.6% shortening or ~4.2% extension until a
        // complete matching period can be spliced without resampling.
        if catchingUp {
            adjustment = max(0, adjustment) + (depth > target + 3 ? (frames * 11 + 120) / 240 : frames / 40)
        } else if stretch {
            adjustment = min(0, adjustment) - frames / 24
        } else {
            adjustment = 0
            return pcm
        }
        guard abs(adjustment) >= frames / 10 else { return pcm }
        let lag = match(pcm)
        guard abs(adjustment) >= lag else { return pcm }
        let shift = catchingUp ? lag : -lag
        let length = frames - shift
        let result: AVAudioPCMBuffer
        if catchingUp {
            result = pcm
        } else {
            guard let longer = AVAudioPCMBuffer(pcmFormat: pcm.format, frameCapacity: AVAudioFrameCount(length))
            else { return pcm }
            result = longer
        }
        adjustment -= shift
        let seam = min(length, frames) - overlap
        for channel in 0..<channels {
            let input = pcm.floatChannelData![channel]
            let output = result.floatChannelData![channel]
            if !catchingUp {
                output.update(from: input, count: seam)
                (output + frames).update(from: input + frames - lag, count: lag)
            }
            for i in 0..<overlap {
                let index = seam + i
                let mix = Float(i) / Float(overlap - 1)
                output[index] = input[index] + (input[index + shift] - input[index]) * mix
            }
        }
        result.frameLength = AVAudioFrameCount(length)
        return result
    }

    // Continue from the end of the previous waveform, blending through the
    // loop seam. The same prediction bridges the join back to real samples.
    private mutating func prediction() -> AVAudioPCMBuffer? {
        guard let history else { return nil }
        if period == 0 { period = match(history) }
        return history
    }

    private func predicted(_ history: AVAudioPCMBuffer, channel: Int, frame: Int) -> Float {
        let samples = history.floatChannelData![channel]
        let end = Int(history.frameLength)
        let phase = frame % period
        let index = end - period + phase
        let blend = min(period / 2, overlap)
        var sample = samples[index]
        if phase >= period - blend {
            let mix = Float(phase - (period - blend) + 1) / Float(blend)
            sample += (samples[index - period] - sample) * mix
        }
        // Even a poor match on a transient must begin at the last actual sample.
        if frame < frames / 20 {
            sample = samples[end - 1] + (sample - samples[end - 1]) * Float(frame) / Float(frames / 20)
        }
        return sample
    }

    @discardableResult
    mutating func receive(_ pcm: AVAudioPCMBuffer, depth: Int, discontinuity: Bool,
                          target: Int = ScreenAudioTiming.minimum, stretch: Bool = false) -> AVAudioPCMBuffer {
        if discontinuity { adjustment = 0; catchingUp = false }
        if history == nil || losses > 0 || discontinuity {
            let previous = prediction()
            let gain: Float = losses == 1 ? 0.65 : 1
            for channel in 0..<channels {
                let samples = pcm.floatChannelData![channel]
                for i in 0..<overlap {
                    let mix = Float(i) / Float(overlap - 1)
                    let old = previous.map { predicted($0, channel: channel, frame: losses * frames + i) } ?? 0
                    samples[i] = old * gain * (1 - mix) + samples[i] * mix
                }
            }
        }
        // Apple's Opus decoder can trim priming samples from its first output.
        let result = pcm.frameLength == frames
            ? adjust(pcm, depth: depth, target: target, stretch: stretch) : pcm
        history = result
        period = 0
        losses = 0
        return result
    }

    mutating func conceal() -> AVAudioPCMBuffer? {
        guard let previous = prediction(),
              let pcm = AVAudioPCMBuffer(pcmFormat: previous.format, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)
        let start: Float = losses == 0 ? 1 : 0.65
        let end: Float = losses == 0 ? 0.65 : 0
        for channel in 0..<channels {
            let samples = pcm.floatChannelData![channel]
            for i in 0..<frames {
                let gain = start + (end - start) * Float(i) / Float(frames - 1)
                samples[i] = predicted(previous, channel: channel, frame: losses * frames + i) * gain
            }
        }
        losses += 1
        if losses == 2 { history = nil }
        return pcm
    }
}

/// v1 microphone packets contain exactly 20 ms of 16 kHz mono little-endian PCM16.
/// Their sequence clock, buffering and waveform processing are shared with screen audio.
enum ScreenMicrophonePCM {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    static let packetBytes = 640

    static func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard packet.count == packetBytes,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(packetBytes / 2)),
              let samples = buffer.floatChannelData?[0] else { return nil }
        packet.withUnsafeBytes { bytes in
            for i in 0..<(packetBytes / 2) {
                samples[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32_768
            }
        }
        buffer.frameLength = buffer.frameCapacity
        return buffer
    }
}

/// The player asks for one frame at a time, independently of packet arrivals.
/// Rebuffer after silence, retaining the sequence floor to reject late packets.
final class ScreenAudioPlayout {
    private let decoder: ScreenSystemAudioDecoder?
    private let format: AVAudioFormat
    let framesPerPacket: Int
    private var waveform: ScreenAudioWaveform
    private var jitter = ScreenAudioJitterBuffer()
    private var timing = ScreenAudioTiming()
    private var lastArrival: ContinuousClock.Instant?
    private var firstArrival: ContinuousClock.Instant?
    private var freshOnly = false
    private var concealed: [(sequence: UInt32, time: ContinuousClock.Instant)] = []
    private var lastOutput: ContinuousClock.Instant?
    private var running = false
    private(set) var deadline: ContinuousClock.Instant?
    var targetPackets: Int { timing.target }
    var bufferedPackets: Int { jitter.count }
    var consecutiveLosses: Int { waveform.losses }

    init(microphone: Bool = false) throws {
        decoder = microphone ? nil : try ScreenSystemAudioDecoder()
        format = microphone ? ScreenMicrophonePCM.format : ScreenAudioFormat.pcm
        framesPerPacket = Int(format.sampleRate) / 50
        waveform = ScreenAudioWaveform(format: format)
    }

    private func decode(_ data: Data) -> AVAudioPCMBuffer? {
        if let decoder { return try? decoder.decode(data) }
        return ScreenMicrophonePCM.decode(data)
    }

    // A suspended renderer may also miss its scheduled wakeup. Keep the sequence
    // floor, but never play a stale startup window or splice against old PCM.
    private func expireIfNeeded(at now: ContinuousClock.Instant) {
        let idle = lastArrival.map { now - $0 >= ScreenAudioTiming.stale } ?? false
        let reference = running ? lastOutput : firstArrival
        let limit = Duration.milliseconds(running ? 400 : timing.preroll * 20 + 200)
        guard idle || reference.map({ now - $0 >= limit }) == true else { return }
        // After a long pause collect a fresh window, even if the network
        // delivers an entire backlog at once. Don't restart on its oldest tail.
        freshOnly = true
        jitter.expire()
        decoder?.reset()
        waveform = ScreenAudioWaveform(format: format)
        timing = ScreenAudioTiming()
        concealed.removeAll()
        lastArrival = nil
        running = false
        firstArrival = nil
        deadline = nil
    }

    func insert(_ packet: ScreenAudioPacket, at now: ContinuousClock.Instant) {
        expireIfNeeded(at: now)
        let previous = jitter.newestSequence
        let depth = jitter.count
        let capacity = freshOnly ? ScreenAudioTiming.minimum + 1 : ScreenAudioTiming.capacity
        guard jitter.insert(packet, capacity: capacity) else {
            // A packet actually arriving after concealment is evidence of delay.
            // A permanent loss or a duplicate of played audio isn't.
            if let index = concealed.firstIndex(where: { $0.sequence == packet.sequence }) {
                let lost = concealed.remove(at: index)
                if now - lost.time < ScreenAudioTiming.stale { timing.disturbance(extra: 5, at: now) }
            }
            return
        }
        if !running, jitter.count == 1 { firstArrival = now }
        defer { lastArrival = now }
        guard let lastArrival, running || waveform.losses == 2 else { return }
        // Only react to a dry queue once fresh data returns. Stopping or fading
        // out at the end of a stream must not train the next session.
        if !running && waveform.losses == 2 && depth == 0 {
            timing.disturbance(extra: 10, at: now)
        } else if now - lastArrival >= .milliseconds(180) {
            timing.disturbance(extra: depth <= 2 ? 5 : 0, at: now)
        } else if let previous, Int32(bitPattern: previous &- packet.sequence) >= 9 {
            timing.disturbance(extra: 0, at: now)
        } else {
            timing.stableArrival(at: now)
        }
    }

    func next(scheduledFrames: Int, at now: ContinuousClock.Instant) -> AVAudioPCMBuffer? {
        expireIfNeeded(at: now)
        let resuming = !running
        if resuming {
            guard jitter.count >= ScreenAudioTiming.minimum, let firstArrival else {
                deadline = nil
                return nil
            }
            let start = firstArrival + .milliseconds(timing.preroll * 20)
            if now < start {
                // When a stall releases an entire window, don't add another
                // silent wait. Allow the rest of a reversed burst to arrive.
                let reorderUntil = firstArrival + .milliseconds(10)
                let burst = waveform.losses == 2 && jitter.count > ScreenAudioTiming.minimum &&
                    (now - firstArrival <= .milliseconds(20) || deadline == reorderUntil)
                if freshOnly || (!burst && !jitter.hasFullStart(timing.preroll)) {
                    deadline = start
                    return nil
                }
                if burst, now < reorderUntil, jitter.hasGap || !jitter.hasFullStart(ScreenAudioTiming.minimum) {
                    deadline = reorderUntil
                    return nil
                }
            }
            running = true
            freshOnly = false
            self.firstArrival = nil
        } else if jitter.hasGap, waveform.losses < 2, scheduledFrames >= framesPerPacket / 2 {
            // A render completion can race an arriving packet. Spend at most half
            // the remaining audio (up to 10 ms), never extending the same deadline.
            let limit = deadline ?? now + .milliseconds(min(10, scheduledFrames * 10 / framesPerPacket))
            if now < limit {
                deadline = limit
                return nil
            }
        }
        deadline = nil
        lastOutput = now
        let frames = framesPerPacket
        let depth = jitter.count + (scheduledFrames + frames - 1) / frames
        if jitter.count > 0 || waveform.losses < 2 {
            switch jitter.take(resuming: resuming || waveform.losses == 2) {
            case let .packet(data, discontinuity):
                let reset = discontinuity || waveform.losses == 2
                if reset { decoder?.reset() }
                if let pcm = decode(data), pcm.frameLength >= frames / 2 {
                    let stretch = timing.shouldStretch(depth: depth, at: now)
                    return waveform.receive(pcm, depth: depth, discontinuity: reset,
                                            target: timing.target, stretch: stretch)
                }
                decoder?.reset()
            case .missing:
                if jitter.count > 0, let next = jitter.next {
                    if concealed.count == 8 { concealed.removeFirst() }
                    concealed.append((next &- 1, now))
                }
            case .wait:
                break
            }
            if let pcm = waveform.conceal() {
                if waveform.losses == 2 && jitter.count == 0 { running = false }
                return pcm
            }
        }
        running = false
        if jitter.count > 0 { firstArrival = now }
        return nil
    }
}

/// One instance per engine. All codec, scheduling and completion work is serialized
/// off the UI and audio render threads. Retired engines cannot refill a new player.
final class ScreenAudioScheduler {
    private let queue = DispatchQueue(label: "dev.hideden.jika.screen-audio.playout", qos: .userInteractive)
    private let playout: ScreenAudioPlayout
    private let player: AVAudioPlayerNode
    private var scheduled = 0
    private var scheduledBuffers = 0
    private var scheduledEnd: AVAudioFramePosition = 0
    private var stopped = false
    private var wakeup: ContinuousClock.Instant?

    init(player: AVAudioPlayerNode, microphone: Bool = false) throws {
        self.player = player
        self.playout = try ScreenAudioPlayout(microphone: microphone)
    }

    func enqueue(_ packet: ScreenAudioPacket) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.playout.insert(packet, at: .now)
            self.fill()
        }
    }

    private func fill() {
        guard player.engine?.isRunning == true else { return }
        // A 1024-sample render can consume one packet and part of the next.
        // Completion counts alone overestimate the reserve, especially after a splice.
        var position: AVAudioFramePosition = 0
        if player.isPlaying, let time = player.lastRenderTime, time.isSampleTimeValid,
           let elapsed = player.playerTime(forNodeTime: time), elapsed.isSampleTimeValid {
            position = elapsed.sampleTime
        }
        if scheduled == 0 || scheduledEnd < position { scheduledEnd = position }
        var remaining = min(scheduled, Int(scheduledEnd - position))
        let reserve = playout.framesPerPacket * 6 / 5 // 24 ms
        // One stretched packet can exceed the reserve. Without a following
        // packet its completion arrives too late to fill the same render slice.
        while (remaining < reserve || scheduledBuffers < 2), scheduled < 3 * playout.framesPerPacket,
              let pcm = playout.next(scheduledFrames: remaining, at: .now) {
            let frames = Int(pcm.frameLength)
            scheduled += frames
            scheduledBuffers += 1
            remaining += frames
            scheduledEnd += AVAudioFramePosition(frames)
            player.scheduleBuffer(pcm, completionCallbackType: .dataRendered) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, !self.stopped else { return }
                    self.scheduled -= frames
                    self.scheduledBuffers -= 1
                    self.fill()
                }
            }
        }
        // A gap between the two startup packets may still be reorderable.
        // Don't start a large render slice with just the first packet scheduled.
        if scheduled > 0, playout.deadline == nil, !player.isPlaying { player.play() }
        guard wakeup != playout.deadline else { return }
        wakeup = playout.deadline
        if let wakeup {
            let delay = max(0, (wakeup - .now) / .seconds(1))
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.stopped, self.wakeup == wakeup else { return }
                self.fill()
            }
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            player.stop()
        }
    }
}
