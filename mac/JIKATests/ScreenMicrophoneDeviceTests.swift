import AVFoundation
import CoreAudio
import XCTest
@testable import JIKA

final class ScreenMicrophoneDeviceTests: XCTestCase {
    func testPublicInputContainsOnlyAlwaysMutedRendererTap() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Requires Core Audio process taps") }
        // This is a description only. Publishing the device would affect the user's audio setup.
        let description = ScreenMicrophoneRenderer.tapDescription(for: 17)
        XCTAssertEqual(description.processes, [17])
        XCTAssertFalse(description.isExclusive)
        XCTAssertFalse(description.isPrivate)
        XCTAssertTrue(description.isMono)
        XCTAssertEqual(description.muteBehavior, .muted)
        let guardTap = ScreenMicrophoneRenderer.tapDescription(for: 17, privateGuard: true)
        XCTAssertTrue(guardTap.isPrivate)
        XCTAssertEqual(guardTap.muteBehavior, .muted)
        XCTAssertEqual(guardTap.processes, [17])
        XCTAssertNotEqual(description.uuid, guardTap.uuid)
        let mute = ScreenMicrophoneRenderer.aggregateDescription(for: guardTap.uuid, privateGuard: true)
        XCTAssertEqual(mute[kAudioAggregateDeviceIsPrivateKey] as? Int, 1)
        XCTAssertNil(mute[kAudioAggregateDeviceSubDeviceListKey])
        let aggregate = ScreenMicrophoneRenderer.aggregateDescription(for: description.uuid)
        XCTAssertEqual(aggregate[kAudioAggregateDeviceIsPrivateKey] as? Int, 0)
        XCTAssertNotEqual(mute[kAudioAggregateDeviceUIDKey] as? String, aggregate[kAudioAggregateDeviceUIDKey] as? String)
        XCTAssertNil(aggregate[kAudioAggregateDeviceSubDeviceListKey])
        let taps = try XCTUnwrap(aggregate[kAudioAggregateDeviceTapListKey] as? [[String: String]])
        XCTAssertEqual(taps, [[kAudioSubTapUIDKey: description.uuid.uuidString]])
        XCTAssertEqual(description.uuid, ScreenMicrophoneRenderer.tapDescription(for: 33).uuid)
    }

    func testSyntheticPCMThroughOfflineRenderer() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 320)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        let bytes = Data((0..<640).map { $0.isMultiple(of: 2) ? 0 : 64 })
        let pcm = try XCTUnwrap(ScreenMicrophonePCM.decode(bytes))
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 320))
        try engine.start()
        defer { engine.stop() }
        player.scheduleBuffer(pcm)
        player.play()
        XCTAssertEqual(try engine.renderOffline(320, to: output), .success)
        XCTAssertEqual(output.frameLength, 320)
        XCTAssertEqual(try XCTUnwrap(output.floatChannelData?[0])[160], 0.5, accuracy: 0.001)
    }

    func testMonoPCM16LittleEndianRendersSignedSamplesAndRejectsIncompletePackets() throws {
        var packet = Data([0x00, 0x80, 0xff, 0x7f, 0xff, 0xff, 0x00, 0x40])
        packet.append(Data(count: 640 - packet.count))
        let pcm = try XCTUnwrap(ScreenMicrophonePCM.decode(packet))
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        XCTAssertEqual(pcm.frameLength, 320)
        XCTAssertEqual(channel[0], -1)
        XCTAssertEqual(channel[1], Float(Int16.max) / 32_768)
        XCTAssertEqual(channel[2], -1 / 32_768)
        XCTAssertEqual(channel[3], 0.5)
        XCTAssertEqual(channel[4], 0)
        XCTAssertNil(ScreenMicrophonePCM.decode(Data(packet.dropFirst())))
    }

    func testLocalPipePreservesSequenceAndRejectsExpiredOrTruncatedVoice() throws {
        let original = ScreenAudioPacket(sequence: .max, data: Data(repeating: 0xa1, count: 640))
        let bytes = ScreenMicrophonePipe.encode(original, now: 100)
        XCTAssertEqual(bytes.count, ScreenMicrophonePipe.size)
        let packet = try XCTUnwrap(ScreenMicrophonePipe.decode(bytes, now: 200))
        XCTAssertEqual(packet.sequence, original.sequence)
        XCTAssertEqual(packet.data, original.data)
        XCTAssertNil(ScreenMicrophonePipe.decode(bytes.dropLast(), now: 200))
        XCTAssertNil(ScreenMicrophonePipe.decode(bytes, now: 400_000_100))
    }

    func testWorkerClosedBeforeActivationDoesNotInitializeHardware() throws {
        let process = Process()
        process.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        process.environment = [:]
        process.arguments = [ScreenMicrophoneRenderer.argument]
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, EXIT_FAILURE)
    }
}
