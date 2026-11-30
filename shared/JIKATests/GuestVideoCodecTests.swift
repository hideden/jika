import CoreGraphics
import CoreMedia
import CoreVideo
import VideoToolbox
import XCTest
@testable import JIKA

final class GuestVideoCodecTests: XCTestCase {
    func testReceiverDecodesMacHardwareHighProfileKeyframe() async throws {
        // One 320×192 gray frame from the Mac hardware encoder. Keeping the
        // original SPS exercises the Mac sender format on iOS software decoders too.
        let fixture = """
        SkhWMQEAAUAAwAAJAAQAAMzZBgEhkHFLAAAAAQAAAHInZAAVrFaBQZko7jywAAAANQYFLUdWStxcTEM/
        lO/FETzRQ6gBAAADAAEDAAADAAECAAlgAAsAAAMAAAMAACVYDAORKwGAAAAANSW4IB/eCOVM/4Ky+m1D
        bsxXyrGbde0iq+ctoAAtLgqfIjiege9+9AXAAAHSIz3poj+ei4gg
        """
        let packet = try XCTUnwrap(Data(base64Encoded: fixture, options: .ignoreUnknownCharacters))
        let keyframe = try XCTUnwrap(GuestVideoPacket.parse(packet))
        XCTAssertEqual(keyframe.codec, .h264)
        XCTAssertEqual(keyframe.sps.dropFirst().first, 100) // H.264 High profile_idc.
        let result = Results()
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) })
        defer { decoder.reset() }
        decoder.decode(packet)
        try await waitFor("Mac hardware frame decoded") { result.lastImage != nil }
        XCTAssertEqual(result.lastImage?.width, 320)
        XCTAssertEqual(result.lastImage?.height, 192)
    }

    func testMovingFramesDecodeAndQualityChangeStartsNewStream() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) }, onNeedsKeyFrame: { result.addRequest() })
        defer { encoder.finish(); decoder.reset() }

        try await submit(to: encoder, width: 2560, height: 1600, until: "high quality output") {
            result.packets.count >= 3 || result.error != nil
        }
        XCTAssertNil(result.error)
        let high = result.packets
        let initial = try XCTUnwrap(GuestVideoPacket.parse(high[0]))
        XCTAssertTrue(initial.isKeyFrame)
        XCTAssertEqual(initial.width, 2560)
        XCTAssertEqual(initial.height, 1600)
        XCTAssertTrue(high.dropFirst().contains { !GuestVideoPacket.isKeyFrame($0) })
        for (index, packet) in high.enumerated() {
            decoder.decode(packet)
            try await waitFor("decode high quality frame \(index)") { result.imageCount > index }
        }
        let first = try XCTUnwrap(result.firstImage)
        let last = try XCTUnwrap(result.lastImage)
        XCTAssertEqual(last.width, 2560)
        XCTAssertEqual(last.height, 1600)
        XCTAssertNotEqual(first.dataProvider?.data as Data?, last.dataProvider?.data as Data?)

        encoder.setProfile(GuestVideoProfile(quality: .medium, framesPerSecond: 10))
        try await waitFor("a stationary desktop refreshes at the selected resolution") {
            result.packets.contains { GuestVideoPacket.parse($0)?.width == 1920 } || result.error != nil
        }
        try await submit(to: encoder, width: 2560, height: 1600, until: "new medium quality keyframe and inter frame") {
            result.packets.contains {
                guard let frame = GuestVideoPacket.parse($0) else { return false }
                return frame.width == 1920 && frame.sequence == 2
            } || result.error != nil
        }
        XCTAssertNil(result.error)
        let mediumKey = try XCTUnwrap(result.packets.first { GuestVideoPacket.parse($0)?.width == 1920 })
        let medium = try XCTUnwrap(GuestVideoPacket.parse(mediumKey))
        XCTAssertTrue(medium.isKeyFrame)
        XCTAssertNotEqual(medium.streamID, initial.streamID)
        XCTAssertEqual(medium.sequence, 1)
        XCTAssertEqual(medium.height, 1200)
        decoder.decode(mediumKey)
        try await waitFor("display switches to medium size") { result.lastImage?.width == 1920 }
        XCTAssertEqual(result.lastImage?.height, 1200)
        let mediumInter = try XCTUnwrap(result.packets.first {
            guard let packet = GuestVideoPacket.parse($0) else { return false }
            return packet.streamID == medium.streamID && packet.sequence == 2
        })
        let before = result.imageCount
        decoder.decode(high[0])
        decoder.decode(mediumInter)
        try await waitFor("medium stream continues after an old keyframe arrives") { result.imageCount > before }
        XCTAssertEqual(result.lastImage?.width, 1920)
        XCTAssertEqual(result.imageCount, before + 1)
        XCTAssertEqual(result.requests, 0)
    }

    func testSixtyHzCaptureProducesAdaptiveRatesWithoutRestartingSameSizeStream() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) }, onNeedsKeyFrame: { result.addRequest() })
        defer { encoder.finish(); decoder.reset() }

        encoder.encode(try testBuffer(width: 320, height: 192, position: 0), at: .zero)
        try await waitFor("Warm up encoder") { result.packets.count == 1 }
        var tick: Int64 = 1
        for fps: Double in [60, 30, 20, 15, 12.5, 10] {
            encoder.setProfile(GuestVideoProfile(quality: .high, framesPerSecond: fps))
            let start = result.packets.count
            for _ in 0..<60 {
                let pixels = try testBuffer(width: 320, height: 192, position: Int(tick))
                encoder.encode(pixels, at: CMTime(value: tick, timescale: 60))
                tick += 1
                try await Task.sleep(for: .milliseconds(12))
            }
            try await Task.sleep(for: .milliseconds(150))
            let count = result.packets.count - start
            // The last changed picture is delivered when the synthetic desktop goes idle.
            XCTAssertTrue((Int(fps) - 1...Int(fps) + 1).contains(count), "Target \(fps) fps encoded \(count) frames")
            XCTAssertNil(result.error)
        }

        let packets = result.packets
        let first = try XCTUnwrap(GuestVideoPacket.parse(try XCTUnwrap(packets.first)))
        for (index, data) in packets.enumerated() {
            let packet = try XCTUnwrap(GuestVideoPacket.parse(data))
            XCTAssertEqual(packet.streamID, first.streamID)
            XCTAssertEqual(packet.sequence, UInt32(index + 1))
            XCTAssertEqual(packet.width, 320)
            XCTAssertEqual(packet.height, 192)
            decoder.decode(data)
            try await waitFor("Ordered picture after cadence change") { result.imageCount == index + 1 }
        }
        XCTAssertEqual(result.requests, 0)
    }

    func testHalfFPSProducesDecodableFramesTwoSecondsApart() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) })
        defer { encoder.finish(); decoder.reset() }

        let floor = GuestVideoProfile(quality: .high, framesPerSecond: 0.5)
        XCTAssertEqual(floor.frameDuration, CMTime(value: 2, timescale: 1))
        XCTAssertEqual(GuestVideoProfile(quality: .high, framesPerSecond: 29.5).frameDuration, CMTime(value: 2, timescale: 59))
        encoder.setProfile(floor)
        let clock = CMClockGetHostTimeClock()
        let deadline = ContinuousClock.now + .seconds(12)
        var tick = 0
        while result.packets.count < 4 && result.error == nil && ContinuousClock.now < deadline {
            encoder.encode(try testBuffer(width: 320, height: 192, position: tick), at: CMClockGetTime(clock))
            tick += 1
            try await Task.sleep(for: .milliseconds(33))
        }
        XCTAssertNil(result.error)
        // The hardware session is created for the first sample. Measure after
        // this one-off startup cost so the intervals describe steady delivery.
        let times = result.packetTimes.dropFirst()
        XCTAssertEqual(times.count, 3)
        let intervals = zip(times, times.dropFirst()).map { $1 - $0 }
        for interval in intervals { XCTAssertEqual(interval, 2, accuracy: 0.4) }
        let timing = XCTAttachment(string: "H.264 intervals at 0.5 fps (seconds): \(intervals)")
        timing.name = "Half-fps delivery intervals"
        timing.lifetime = .keepAlways
        add(timing)

        for (index, frame) in result.packets.enumerated() {
            let parsed = try XCTUnwrap(GuestVideoPacket.parse(frame))
            XCTAssertEqual(parsed.sequence, UInt32(index + 1))
            if index == 0 { XCTAssertTrue(parsed.isKeyFrame) }
            decoder.decode(frame)
            try await waitFor("Decoded half-fps picture") { result.imageCount == index + 1 }
        }
        XCTAssertTrue(result.packets.dropFirst().contains { !GuestVideoPacket.isKeyFrame($0) })
        XCTAssertNotEqual(result.firstImage?.dataProvider?.data as Data?, result.lastImage?.dataProvider?.data as Data?)
    }

    func testSparseH264UpdatesUseLongKeyframeIntervalAndRecoverImmediately() async throws {
        try await checkSparseUpdates(codec: .h264)
    }

    func testHEVCHardwareRoundTripAndStationaryRecovery() async throws {
        guard #available(iOS 17.4, *), GuestVideoCodec.canDecodeHEVC else { throw XCTSkip("No HEVC hardware decoder") }
        let hardware = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        guard VTCopySupportedPropertyDictionaryForEncoder(width: 320, height: 192, codecType: kCMVideoCodecType_HEVC,
                                                           encoderSpecification: hardware, encoderIDOut: nil,
                                                           supportedPropertiesOut: nil) == noErr else {
            throw XCTSkip("No HEVC hardware encoder")
        }
        try await checkSparseUpdates(codec: .hevc)
    }

    private func checkSparseUpdates(codec: GuestVideoCodec) async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(codec: codec, onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, codec in result.addImage(image, codec: codec) },
                                        onNeedsKeyFrame: { result.addRequest() })
        defer { encoder.finish(); decoder.reset() }
        let pixels = try testBuffer(width: 320, height: 192, position: 1)
        // Advance the source clock without waiting an hour. Each individual sample
        // must be displayed even when the encoder never receives a subsequent one.
        for (n, seconds) in [0, 2, 3_600].enumerated() {
            encoder.encode(pixels, at: CMTime(value: Int64(seconds), timescale: 1))
            try await waitFor("Sparse encoded frame") { result.packets.count == n + 1 || result.error != nil }
            XCTAssertNil(result.error)
            let data = try XCTUnwrap(result.packets.last)
            let packet = try XCTUnwrap(GuestVideoPacket.parse(data))
            XCTAssertEqual(packet.codec, codec)
            XCTAssertEqual(packet.isKeyFrame, n != 1)
            if codec == .hevc, packet.isKeyFrame {
                XCTAssertFalse(packet.vps.isEmpty)
                var invalidVPS = data
                invalidVPS[32] = 0
                XCTAssertNil(GuestVideoPacket.parse(invalidVPS))
                var invalidMagic = data
                invalidMagic[3] = 0x31
                XCTAssertNil(GuestVideoPacket.parse(invalidMagic))
            }
            decoder.decode(data)
            try await waitFor("Decoded sparse frame") { result.imageCount == n + 1 }
            XCTAssertEqual(result.lastCodec, codec)
        }
        encoder.forceKeyFrame()
        try await waitFor("Idle replay") { result.packets.count == 4 || result.error != nil }
        let replay = try XCTUnwrap(result.packets.last)
        XCTAssertTrue(GuestVideoPacket.isKeyFrame(replay))
        decoder.decode(replay)
        try await waitFor("Decoded replay") { result.imageCount == 4 }
        XCTAssertEqual(result.requests, 0)
    }

    func testLastTextChangeArrivingBeforeTenFpsDeadlineReachesIdleViewer() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) })
        defer { encoder.finish(); decoder.reset() }
        encoder.setProfile(GuestVideoProfile(quality: .high, framesPerSecond: 10))
        encoder.encode(try testBuffer(width: 320, height: 192, position: 0), at: .zero)
        try await waitFor("First picture") { result.packets.count == 1 }
        encoder.encode(try testBuffer(width: 320, height: 192, position: 1), at: CMTime(value: 1, timescale: 30))
        try await waitFor("Last picture is delivered without another captured frame") { result.packets.count == 2 }
        for (index, data) in result.packets.enumerated() {
            decoder.decode(data)
            try await waitFor("Decoded stationary picture") { result.imageCount == index + 1 }
        }
        XCTAssertNotEqual(result.firstImage?.dataProvider?.data as Data?, result.lastImage?.dataProvider?.data as Data?)
        XCTAssertNil(result.error)
        encoder.encode(try testBuffer(width: 320, height: 192, position: 2), at: CMTime(value: 2, timescale: 30))
        encoder.finish()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(result.packets.count, 2, "Finishing a capture cancels its pending idle refresh")
    }

    func testPresetsFitRetinaAndPortraitDisplaysWithoutUpscaling() throws {
        for (quality, long, short) in [(GuestVideoQuality.high, 2560, 1600), (.medium, 1920, 1200), (.low, 640, 400)] {
            let landscape = try XCTUnwrap(GuestVideoPacket.fit(width: 3840, height: 2400, quality: quality))
            XCTAssertEqual(landscape.width, long)
            XCTAssertEqual(landscape.height, short)
            let portrait = try XCTUnwrap(GuestVideoPacket.fit(width: 2400, height: 3840, quality: quality))
            XCTAssertEqual(portrait.width, short)
            XCTAssertEqual(portrait.height, long)
            let small = try XCTUnwrap(GuestVideoPacket.fit(width: 600, height: 360, quality: quality))
            XCTAssertEqual(small.width, 600)
            XCTAssertEqual(small.height, 360)
        }
    }

    func testViewportFitsSourceOrientationWithinQualityLimitWithoutUpscaling() throws {
        let portrait = try XCTUnwrap(ScreenVideoViewport(width: 900, height: 1600))
        let landscape = try XCTUnwrap(ScreenVideoViewport(width: 1600, height: 900))
        let wideSource = try XCTUnwrap(GuestVideoPacket.fit(width: 3840, height: 2400, quality: .high, viewport: portrait))
        XCTAssertEqual(wideSource.width, 900)
        XCTAssertEqual(wideSource.height, 562)
        let tallSource = try XCTUnwrap(GuestVideoPacket.fit(width: 2400, height: 3840, quality: .high, viewport: landscape))
        XCTAssertEqual(tallSource.width, 562)
        XCTAssertEqual(tallSource.height, 900)
        let low = try XCTUnwrap(GuestVideoPacket.fit(width: 3840, height: 2400, quality: .low, viewport: portrait))
        XCTAssertEqual(low.width, 640)
        XCTAssertEqual(low.height, 400)
        let small = try XCTUnwrap(GuestVideoPacket.fit(width: 600, height: 360, quality: .high, viewport: portrait))
        XCTAssertEqual(small.width, 600)
        XCTAssertEqual(small.height, 360)
    }

    func testViewportResizeRefreshesStationaryDesktopOnlyWhenOutputSizeChanges() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        defer { encoder.finish() }
        encoder.encode(try testBuffer(width: 1600, height: 1000, position: 0), at: .zero)
        try await waitFor("Initial full-size desktop") { result.packets.count >= 1 || result.error != nil }
        let original = try XCTUnwrap(result.packets.first.flatMap(GuestVideoPacket.parse))
        XCTAssertEqual(original.width, 1600)
        XCTAssertEqual(original.height, 1000)

        encoder.setViewerViewport(try XCTUnwrap(ScreenVideoViewport(width: 800, height: 1200)))
        try await waitFor("A still desktop emits the reduced resolution") { result.packets.count >= 2 || result.error != nil }
        let reduced = try XCTUnwrap(result.packets.last.flatMap(GuestVideoPacket.parse))
        XCTAssertTrue(reduced.isKeyFrame)
        XCTAssertNotEqual(reduced.streamID, original.streamID)
        XCTAssertEqual(reduced.width, 800)
        XCTAssertEqual(reduced.height, 500)

        encoder.setViewerViewport(try XCTUnwrap(ScreenVideoViewport(width: 800, height: 1400)))
        encoder.forceKeyFrame()
        try await waitFor("Explicit replay keeps the same stream after a nonbinding resize") {
            result.packets.count >= 3 || result.error != nil
        }
        XCTAssertEqual(result.packets.count, 3)
        let replay = try XCTUnwrap(result.packets.last.flatMap(GuestVideoPacket.parse))
        XCTAssertEqual(replay.streamID, reduced.streamID)
        XCTAssertEqual(replay.sequence, reduced.sequence + 1)

        encoder.setViewerViewport(try XCTUnwrap(ScreenVideoViewport(width: 1400, height: 800)))
        try await waitFor("Rotate a still desktop into a larger viewport") { result.packets.count >= 4 || result.error != nil }
        let rotated = try XCTUnwrap(result.packets.last.flatMap(GuestVideoPacket.parse))
        XCTAssertTrue(rotated.isKeyFrame)
        XCTAssertNotEqual(rotated.streamID, reduced.streamID)
        XCTAssertEqual(rotated.width, 1280)
        XCTAssertEqual(rotated.height, 800)
        XCTAssertNil(result.error)
    }

    func testMissingFrameRequestsKeyFrameAndLaterKeyFrameRecovers() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) }, onNeedsKeyFrame: { result.addRequest() })
        defer { encoder.finish(); decoder.reset() }
        try await submit(to: encoder, width: 640, height: 360, until: "inter frame after a skippable sample") {
            result.packets.dropFirst(2).contains { !GuestVideoPacket.isKeyFrame($0) } || result.error != nil
        }
        XCTAssertNil(result.error)
        let initial = result.packets
        let firstKey = try XCTUnwrap(initial.first)
        XCTAssertTrue(GuestVideoPacket.isKeyFrame(firstKey))
        let laterInter = try XCTUnwrap(initial.dropFirst(2).first { !GuestVideoPacket.isKeyFrame($0) })
        decoder.decode(firstKey)
        try await waitFor("initial picture") { result.imageCount == 1 }
        decoder.decode(laterInter)
        try await waitFor("keyframe request after gap") { result.requests == 1 }
        XCTAssertEqual(result.imageCount, 1)

        // At this point the desktop is stationary: the only new event is
        // the decoder's request for a picture that repairs the sequence gap.
        encoder.forceKeyFrame()
        try await waitFor("forced recovery keyframe on a stationary desktop") {
            result.packets.dropFirst(initial.count).contains(where: GuestVideoPacket.isKeyFrame) || result.error != nil
        }
        XCTAssertNil(result.error)
        let recovery = try XCTUnwrap(result.packets.dropFirst(initial.count).first(where: GuestVideoPacket.isKeyFrame))
        XCTAssertEqual(GuestVideoPacket.parse(recovery)?.streamID, GuestVideoPacket.parse(firstKey)?.streamID)
        decoder.decode(recovery)
        try await waitFor("picture resumes after keyframe") { result.imageCount == 2 }
        decoder.reset()
        decoder.decode(laterInter)
        try await waitFor("reset also requires a keyframe") { result.requests == 2 }
        XCTAssertEqual(result.imageCount, 2)
        encoder.finish()
        let finishedCount = result.packets.count
        encoder.forceKeyFrame()
        encoder.setProfile(GuestVideoProfile(quality: .low, framesPerSecond: 10))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(result.packets.count, finishedCount, "A stopped capture cannot replay its last picture")
    }

    func testParserRejectsInvalidBoundsAndDecoderVerifiesSPS() async throws {
        let result = Results()
        let encoder = GuestVideoEncoder(onPacket: { result.addPacket($0) }, onError: { result.addError($0) })
        let decoder = GuestVideoDecoder(onImage: { image, _, _ in result.addImage(image) }, onNeedsKeyFrame: { result.addRequest() })
        defer { encoder.finish(); decoder.reset() }
        try await submit(to: encoder, width: 640, height: 360, until: "encoded keyframe") {
            !result.packets.isEmpty || result.error != nil
        }
        XCTAssertNil(result.error)
        let key = try XCTUnwrap(result.packets.first)
        XCTAssertNil(GuestVideoPacket.parse(key.dropLast()))
        XCTAssertNil(GuestVideoPacket.parse(Data(count: GuestVideoPacket.maximumPacketBytes + 1)))
        var badFlags = key
        badFlags[4] = 2
        XCTAssertNil(GuestVideoPacket.parse(badFlags))

        // Claim a smaller width while retaining the encoder's actual SPS.
        var mismatchedSize = key
        mismatchedSize[6] = 1
        mismatchedSize[7] = 0
        XCTAssertNotNil(GuestVideoPacket.parse(mismatchedSize))
        decoder.decode(mismatchedSize)
        try await waitFor("SPS dimension mismatch requests recovery") { result.requests == 1 }
        XCTAssertEqual(result.imageCount, 0)
    }

    func testRecoveryRequestDuringCooldownIsDeliveredAfterInputGoesIdle() async throws {
        let result = Results()
        let decoder = GuestVideoDecoder(onImage: { _, _, _ in }, onNeedsKeyFrame: { result.addRequest() })
        defer { decoder.reset() }
        decoder.decode(Data())
        try await waitFor("First keyframe request") { result.requests == 1 }
        decoder.decode(Data())
        decoder.decode(Data())
        try await waitFor("Final request survives cooldown with no subsequent packets") { result.requests == 2 }
    }

    private struct Timeout: Error {}

    private func waitFor(_ label: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(label)
                throw Timeout()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func submit(to encoder: GuestVideoEncoder, width: Int, height: Int,
                        until label: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        var index = 0
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(label)
                throw Timeout()
            }
            let buffer = try testBuffer(width: width, height: height, position: index)
            encoder.encode(buffer, at: CMClockGetTime(CMClockGetHostTimeClock()))
            index += 1
            try await Task.sleep(for: .milliseconds(55))
        }
    }

    private func testBuffer(width: Int, height: Int, position: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        XCTAssertEqual(status, noErr)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
        let rowBytes = CVPixelBufferGetBytesPerRow(image)
        memset(base, 30, rowBytes * height)
        let x = (position * 71) % (width - 120)
        for y in 25..<(height - 25) {
            let pixels = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt32.self)
            for offset in 0..<120 { pixels[offset] = 0xffee_8055 }
        }
        return image
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var encoded: [Data] = []
        private var times: [TimeInterval] = []
        private var totalImages = 0
        private var first: CGImage?
        private var last: CGImage?
        private var codec: GuestVideoCodec?
        private var totalRequests = 0
        private var failure: String?

        var packets: [Data] { lock.withLock { encoded } }
        var packetTimes: [TimeInterval] { lock.withLock { times } }
        var imageCount: Int { lock.withLock { totalImages } }
        var firstImage: CGImage? { lock.withLock { first } }
        var lastImage: CGImage? { lock.withLock { last } }
        var lastCodec: GuestVideoCodec? { lock.withLock { codec } }
        var requests: Int { lock.withLock { totalRequests } }
        var error: String? { lock.withLock { failure } }

        func addPacket(_ packet: Data) {
            lock.withLock {
                encoded.append(packet)
                times.append(ProcessInfo.processInfo.systemUptime)
            }
        }
        func addImage(_ image: CGImage, codec: GuestVideoCodec? = nil) {
            lock.withLock {
                totalImages += 1
                if first == nil { first = image }
                last = image
                self.codec = codec
            }
        }
        func addRequest() { lock.withLock { totalRequests += 1 } }
        func addError(_ error: Error) { lock.withLock { failure = error.localizedDescription } }
    }
}
