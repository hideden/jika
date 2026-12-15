import AVFoundation
import XCTest
@testable import JIKA

final class ScreenSystemAudioTests: XCTestCase {
    // A 20 ms stereo Opus silence packet at 48 kHz, produced by Apple's encoder.
    private let silence = Data([0xfc, 0xff, 0xfe])

    func testDecoderRejectsInvalidSizesAndProducesStereoPCM() throws {
        let decoder = try ScreenSystemAudioDecoder()
        XCTAssertNil(try decoder.decode(Data()))
        XCTAssertNil(try decoder.decode(Data(repeating: 0, count: ScreenAudioFormat.maxPayload + 1)))
        let first = try XCTUnwrap(decoder.decode(silence))
        XCTAssertGreaterThan(first.frameLength, 0)
        XCTAssertEqual(first.format.channelCount, 2)
        XCTAssertEqual(first.format.sampleRate, 48_000)
        let next = try XCTUnwrap(decoder.decode(silence))
        XCTAssertEqual(next.frameLength, 960)
    }

    #if os(iOS)
    @MainActor
    func testPlaybackStartsInSilentModeAndReleasesTheAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        let (category, mode, options) = (session.category, session.mode, session.categoryOptions)
        let player = ScreenSystemAudioPlayer()
        defer {
            player.stop()
            try? session.setCategory(category, mode: mode, options: options)
        }
        try session.setCategory(.ambient)
        try player.play(ScreenAudioPacket(sequence: 1, data: silence))
        try player.play(ScreenAudioPacket(sequence: 2, data: silence))
        XCTAssertEqual(session.category, .playback)
        player.stop()
        XCTAssertEqual(session.category, .ambient)
    }

    @MainActor
    func testListeningEndingDuringDictationRestoresOriginalCategory() throws {
        let session = AVAudioSession.sharedInstance()
        let (category, mode, options) = (session.category, session.mode, session.categoryOptions)
        let listener = UUID()
        defer {
            ScreenAudioPlaybackSession.release(listener)
            try? session.setCategory(category, mode: mode, options: options)
        }
        try session.setCategory(.ambient)
        try ScreenAudioPlaybackSession.acquire(listener)
        try session.setCategory(.playAndRecord, mode: .measurement)
        ScreenAudioPlaybackSession.release(listener)
        XCTAssertEqual(session.category, .playAndRecord)
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        ScreenAudioPlaybackSession.recordingDidRestoreSession()
        XCTAssertEqual(session.category, .ambient)
    }
    #endif

    #if os(macOS)
    func testEvictedCapturePacketsStillAdvanceTheClock() async throws {
        let output = ScreenAudioOutput()
        var iterator = output.packets.stream.makeAsyncIterator()
        output.yield(silence)
        let first = try await iterator.next()
        XCTAssertEqual(first?.sequence, 1)
        for _ in 0..<7 { output.yield(silence) }
        output.packets.continuation.finish()
        var remaining = [UInt32]()
        while let packet = try await iterator.next() { remaining.append(packet.sequence) }
        XCTAssertEqual(remaining, [5, 6, 7, 8])
    }

    func testSplitCaptureBuffersRoundTripAsStereoOpus() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let encoder = try ScreenSystemAudioEncoder(inputFormat: format)
        let decoder = try ScreenSystemAudioDecoder()
        var packets: [Data] = []
        var offset = 0
        // These boundaries deliberately slice through 960-sample Opus frames.
        for length in [513, 1440, 927, 960] {
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
            pcm.frameLength = pcm.frameCapacity
            let channels = try XCTUnwrap(pcm.floatChannelData)
            for frame in 0..<length {
                channels[0][frame] = 0.45 * sin(Float(offset + frame) * 0.02)
                channels[1][frame] = 0.30 * sin(Float(offset + frame) * 0.11)
            }
            try encoder.append(UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList), frames: length) {
                packets.append($0)
            }
            offset += length
        }
        XCTAssertEqual(packets.count, 4)
        for packet in packets {
            XCTAssertLessThanOrEqual(packet.count, ScreenAudioFormat.maxPayload)
            let pcm = try XCTUnwrap(decoder.decode(packet))
            let channels = try XCTUnwrap(pcm.floatChannelData)
            let frames = Int(pcm.frameLength)
            var difference: Float = 0
            for frame in 0..<frames {
                difference += abs(channels[0][frame] - channels[1][frame])
            }
            XCTAssertGreaterThan(difference / Float(frames), 0.10)
        }
    }
    #endif
}
