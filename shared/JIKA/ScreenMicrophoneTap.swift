import AVFoundation

/// Converts the current hardware format to 20 ms of signed 16-bit little-endian mono PCM.
final class ScreenMicrophonePacketizer {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                      channels: 1, interleaved: true)!
    static let packetBytes = 320 * MemoryLayout<Int16>.size
    private let converter: AVAudioConverter
    var inputFormat: AVAudioFormat { converter.inputFormat }
    private var pending = Data()

    init(source: AVAudioFormat) throws {
        guard source.sampleRate > 0, source.channelCount > 0,
              let converter = AVAudioConverter(from: source, to: Self.format) else {
            throw ScreenMicrophoneCapture.Failure.unavailable
        }
        self.converter = converter
        converter.primeMethod = .none
    }

    func packets(for input: AVAudioPCMBuffer) throws -> [Data] {
        guard input.frameLength > 0 else { return [] }
        let frames = ceil(Double(input.frameLength) * Self.format.sampleRate / input.format.sampleRate)
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames) + 32)
        else { throw ScreenMicrophoneCapture.Failure.unavailable }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            status.pointee = supplied ? .noDataNow : .haveData
            if supplied { return nil }
            supplied = true
            return input
        }
        guard status != .error, let samples = output.int16ChannelData?[0] else {
            throw error ?? ScreenMicrophoneCapture.Failure.unavailable as NSError
        }
        let bytes = UnsafeRawBufferPointer(start: samples, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
        var packets: [Data] = []
        var offset = 0
        while offset < bytes.count {
            let count = min(Self.packetBytes - pending.count, bytes.count - offset)
            pending.append(contentsOf: bytes[offset..<(offset + count)])
            offset += count
            if pending.count == Self.packetBytes {
                packets.append(pending)
                pending = Data()
            }
        }
        return packets
    }
}

/// One producer (the input tap) and one consumer (the converter task). Only the
/// tap touches the clock. Conversion and waiting for WebKit stay off its thread.
final class ScreenMicrophoneTap: @unchecked Sendable {
    private struct Chunk {
        let buffer: AVAudioPCMBuffer
        let start, end: Double  // Position in 20 ms packets; taps can span fractional packets.
        let capturedAt: ContinuousClock.Instant
    }

    // Keep a short sender stall recoverable, even with a 20 ms tap. Larger
    // hardware buffers are also bounded by age before sending to the transport.
    static let maxAge: Duration = .milliseconds(300)
    private let chunks = AsyncStream<Chunk>.makeStream(bufferingPolicy: .bufferingNewest(12))
    private var position = 0.0
    private var nextSampleTime: AVAudioFramePosition?
    private var sampleRate = 0.0

    func yield(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime?,
               tolerance: AVAudioFramePosition = 0, now: ContinuousClock.Instant = .now) {
        let rate = buffer.format.sampleRate
        guard rate > 0, buffer.frameLength > 0 else { return }
        let length = AVAudioFramePosition(buffer.frameLength)
        if let time, time.isSampleTimeValid, time.sampleRate == rate {
            if sampleRate == rate, let expected = nextSampleTime, time.sampleTime > expected + tolerance {
                position += Double(time.sampleTime - expected) * 50 / rate
            }
            nextSampleTime = time.sampleTime + length
        } else {
            nextSampleTime = nil
        }
        sampleRate = rate
        let start = position
        position += Double(length) * 50 / rate
        guard let snapshot = buffer.copy() as? AVAudioPCMBuffer else { return }
        chunks.continuation.yield(Chunk(buffer: snapshot, start: start, end: position, capturedAt: now))
    }

    func finish() { chunks.continuation.finish() }

    func deliver(after lastSequence: UInt32,
                 send: (ScreenAudioPacket, ContinuousClock.Instant) async throws -> Void) async throws {
        var packetizer: ScreenMicrophonePacketizer?
        var expected = 0.0
        var emitted: Int64 = 0
        for await chunk in chunks.stream {
            try Task.checkCancellation()
            guard ContinuousClock.now - chunk.capturedAt <= Self.maxAge else { continue }
            if chunk.start != expected || chunk.buffer.format != packetizer?.inputFormat {
                // An eviction or hardware gap must not splice a pre-gap tail into
                // new speech. Recover the absolute clock, including partial taps.
                packetizer = try ScreenMicrophonePacketizer(source: chunk.buffer.format)
                emitted = max(emitted, Int64(chunk.start.rounded()))
            }
            expected = chunk.end
            guard let packetizer else { continue }
            for data in try packetizer.packets(for: chunk.buffer) {
                try Task.checkCancellation()
                emitted += 1
                let sequence = lastSequence &+ UInt32(truncatingIfNeeded: emitted)
                try await send(ScreenAudioPacket(sequence: sequence, data: data), chunk.capturedAt)
            }
        }
    }
}
