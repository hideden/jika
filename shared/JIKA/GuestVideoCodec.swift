import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum GuestVideoQuality: String, CaseIterable, Sendable {
    case high, medium, low

    var framesPerSecond: Int32 { 30 }

    var maximumSize: (long: Int, short: Int) {
        switch self {
        case .high: (2560, 1600)
        case .medium: (1920, 1200)
        case .low: (640, 400)
        }
    }

    var maximumBitRate: Int {
        switch self {
        case .high: 16_000_000
        case .medium: 6_000_000
        case .low: 650_000
        }
    }
}

extension GuestVideoProfile {
    // Supported rates are half-integer fps. A 2-tick numerator represents every
    // reciprocal exactly, including 2/1 seconds at 0.5 fps and 2/59 at 29.5.
    var frameDuration: CMTime { CMTime(value: 2, timescale: CMTimeScale((framesPerSecond * 2).rounded())) }
}

struct GuestVideoPacket {
    static let maximumPacketBytes = 2 * 1024 * 1024
    private static let headerBytes = 32
    private static let maximumParameterBytes = 1024
    private static let magic: UInt32 = 0x4a485631 // JHV1

    let streamID: UInt64
    let sequence: UInt32
    let width: Int
    let height: Int
    let sps: Data
    let pps: Data
    let accessUnit: Data
    // A delayed picture always selects the cursor representation captured with its pixels.
    let cursorMode: GuestCursorMode
    var isKeyFrame: Bool { !sps.isEmpty }

    static func isKeyFrame(_ data: Data) -> Bool { parse(data)?.isKeyFrame == true }

    static func parse(_ data: Data) -> Self? {
        guard (headerBytes + 5...maximumPacketBytes).contains(data.count) else { return nil }
        let header = data.withUnsafeBytes { bytes in
            (
                magic: read(bytes, at: 0, as: UInt32.self), flags: bytes[4], cursor: bytes[5],
                width: Int(read(bytes, at: 6, as: UInt16.self)), height: Int(read(bytes, at: 8, as: UInt16.self)),
                sps: Int(read(bytes, at: 10, as: UInt16.self)), pps: Int(read(bytes, at: 12, as: UInt16.self)),
                padding: read(bytes, at: 14, as: UInt16.self), stream: read(bytes, at: 16, as: UInt64.self),
                sequence: read(bytes, at: 24, as: UInt32.self), sample: Int(read(bytes, at: 28, as: UInt32.self))
            )
        }
        guard header.magic == magic, header.flags <= 1, header.cursor <= 1, header.padding == 0,
              header.stream != 0, header.sequence != 0, validSize(width: header.width, height: header.height),
              header.sps <= maximumParameterBytes, header.pps <= maximumParameterBytes,
              headerBytes + header.sps + header.pps + header.sample == data.count,
              header.flags == 1 ? (header.sps >= 4 && header.pps >= 2) : (header.sps == 0 && header.pps == 0)
        else { return nil }
        let start = data.startIndex + headerBytes
        let ppsStart = start + header.sps
        let sampleStart = ppsStart + header.pps
        let sps = data[start..<ppsStart]
        let pps = data[ppsStart..<sampleStart]
        let accessUnit = data[sampleStart..<data.endIndex]
        guard header.flags == 0 || (sps.first.map { $0 & 0x9f } == 7 && pps.first.map { $0 & 0x9f } == 8),
              validAccessUnit(accessUnit, keyFrame: header.flags == 1) else { return nil }
        return Self(streamID: header.stream, sequence: header.sequence, width: header.width, height: header.height,
                    sps: sps, pps: pps, accessUnit: accessUnit, cursorMode: header.cursor == 0 ? .embedded : .local)
    }

    fileprivate func makeData() -> Data? {
        let size = Self.headerBytes + sps.count + pps.count + accessUnit.count
        guard size <= Self.maximumPacketBytes, sps.count <= Self.maximumParameterBytes,
              pps.count <= Self.maximumParameterBytes, Self.validSize(width: width, height: height) else { return nil }
        var data = Data(capacity: size)
        Self.append(Self.magic, to: &data)
        data.append(isKeyFrame ? 1 : 0)
        data.append(cursorMode == .embedded ? 0 : 1)
        Self.append(UInt16(width), to: &data)
        Self.append(UInt16(height), to: &data)
        Self.append(UInt16(sps.count), to: &data)
        Self.append(UInt16(pps.count), to: &data)
        Self.append(UInt16(0), to: &data)
        Self.append(streamID, to: &data)
        Self.append(sequence, to: &data)
        Self.append(UInt32(accessUnit.count), to: &data)
        data.append(sps)
        data.append(pps)
        data.append(accessUnit)
        return Self.parse(data) == nil ? nil : data
    }

    static func fit(width: Int, height: Int,
                    quality: GuestVideoQuality) -> (width: Int, height: Int)? {
        guard width >= 2, height >= 2 else { return nil }
        let limits = quality.maximumSize
        let scale = min(1, Double(limits.long) / Double(max(width, height)),
                        Double(limits.short) / Double(min(width, height)))
        // H.264 4:2:0 requires even dimensions.
        let adjustedWidth = Int(Double(width) * scale) & ~1
        let adjustedHeight = Int(Double(height) * scale) & ~1
        guard validSize(width: adjustedWidth, height: adjustedHeight) else { return nil }
        return (adjustedWidth, adjustedHeight)
    }

    private static func validSize(width: Int, height: Int) -> Bool {
        min(width, height) >= 2 && width.isMultiple(of: 2) && height.isMultiple(of: 2) &&
            max(width, height) <= GuestVideoQuality.high.maximumSize.long &&
            min(width, height) <= GuestVideoQuality.high.maximumSize.short
    }

    // Samples use four-byte AVCC lengths. Parameter sets appear only in the
    // bounded keyframe header, where the decoder checks their format and size.
    private static func validAccessUnit(_ data: Data, keyFrame: Bool) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            var count = 0
            var hasPicture = false
            while offset < bytes.count {
                guard count < 256, bytes.count - offset >= 5 else { return false }
                let length = Int(read(bytes, at: offset, as: UInt32.self))
                offset += 4
                guard length > 0, length <= bytes.count - offset, bytes[offset] & 0x80 == 0 else { return false }
                switch bytes[offset] & 0x1f {
                case 5 where keyFrame, 1 where !keyFrame: hasPicture = true
                case 6, 9, 12: break
                default: return false
                }
                offset += length
                count += 1
            }
            return hasPicture
        }
    }

    private static func read<T: FixedWidthInteger>(_ bytes: UnsafeRawBufferPointer, at offset: Int, as: T.Type) -> T {
        T(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}

/// Accepts retained BGRA buffers from capture. VideoToolbox and callbacks run off the main actor.
final class GuestVideoEncoder: @unchecked Sendable {
    private struct RawFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let time: CMTime
    }

    private struct EncodedFrame: @unchecked Sendable {
        let status: OSStatus
        let sample: CMSampleBuffer?
    }

    private enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { L("画面配信用の映像を作成できませんでした。") }
    }

    private let queue = DispatchQueue(label: "dev.hideden.jika.guest-video.encode", qos: .userInitiated)
    private let intake = NSLock()
    private var pendingFrame: RawFrame?
    private let onPacket: @Sendable (Data) -> Void
    private let cursorMode: GuestCursorMode
    private let onError: @Sendable (Error) -> Void

    private var session: VTCompressionSession?
    private var scaler: VTPixelTransferSession?
    private var width = 0
    private var height = 0
    private var streamID: UInt64 = 0
    private var nextSequence: UInt32 = 0
    private var epoch: UInt64 = 0
    private var framesInFlight = 0
    private var profile = GuestVideoProfile(quality: .high, framesPerSecond: 30)
    private var lastSourceFrame: RawFrame?
    private var lastInputTime: CMTime?
    private var nextInputTime: Double?
    private var trailingRefresh: DispatchWorkItem?
    private var lastKeyRequestTime: Double?
    private var needsKeyFrame = true
    private var replayRequested = false
    private var failed = false

    init(cursorMode: GuestCursorMode = .embedded, onPacket: @escaping @Sendable (Data) -> Void,
         onError: @escaping @Sendable (Error) -> Void = { _ in }) {
        self.onPacket = onPacket
        self.cursorMode = cursorMode
        self.onError = onError
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
        if let scaler { VTPixelTransferSessionInvalidate(scaler) }
    }

    func encode(_ pixelBuffer: CVPixelBuffer, at time: CMTime) {
        // Keep the latest pixels when capture runs ahead, including the final
        // change on a desktop for which capture then stops delivering frames.
        intake.withLock {
            let alreadyQueued = pendingFrame != nil
            pendingFrame = RawFrame(buffer: pixelBuffer, time: time)
            guard !alreadyQueued else { return }
            queue.async {
                let frame = self.intake.withLock {
                    defer { self.pendingFrame = nil }
                    return self.pendingFrame
                }
                if let frame { self.encodeFrame(frame) }
            }
        }
    }

    func forceKeyFrame() {
        queue.async {
            self.needsKeyFrame = true
            self.replayRequested = self.lastSourceFrame != nil
            self.replayIfRequested()
        }
    }

    // Capture can stop delivering duplicate frames when the desktop is still.
    // Reuse the latest source pixels; a new encode gives the viewer a fresh
    // sequence number and a complete picture for its current stream.
    private func replayIfRequested() {
        guard replayRequested, framesInFlight < 2, let frame = lastSourceFrame else { return }
        replayRequested = false
        encodeFrame(frame, replay: true)
    }

    func setProfile(_ profile: GuestVideoProfile) {
        queue.async {
            guard self.profile != profile else { return }
            let previous = self.profile
            self.profile = profile
            if previous.quality == profile.quality, let session = self.session,
               VTSessionSetProperties(session, propertyDictionary: self.rateProperties(width: self.width, height: self.height)) == noErr {
                self.nextInputTime = self.lastInputTime.map { $0.seconds + profile.frameInterval }
                self.cancelTrailingRefresh()
                if let frame = self.lastSourceFrame, let last = self.lastInputTime, frame.time > last {
                    self.encodeFrame(frame)
                }
                return
            }
            self.invalidate()
            self.failed = false
            // A resolution change (or an encoder that cannot change rates in place)
            // needs a complete picture even if capture has gone quiet.
            if let frame = self.lastSourceFrame { self.encodeFrame(frame) }
        }
    }

    func finish() {
        queue.async {
            self.lastSourceFrame = nil
            self.invalidate()
            self.failed = false
        }
    }

    private func encodeFrame(_ frame: RawFrame, replay: Bool = false) {
        guard !failed, frame.time.isNumeric,
              CVPixelBufferGetPixelFormatType(frame.buffer) == kCVPixelFormatType_32BGRA else { return }
        let timestamp = frame.time.seconds
        guard timestamp.isFinite else { return }
        let sourceWidth = CVPixelBufferGetWidth(frame.buffer)
        let sourceHeight = CVPixelBufferGetHeight(frame.buffer)
        guard let size = GuestVideoPacket.fit(width: sourceWidth, height: sourceHeight, quality: profile.quality) else { return }
        lastSourceFrame = frame
        let last = lastInputTime?.seconds ?? -.infinity
        if size.width != width || size.height != height || (!replay && timestamp < last - 0.5) || nextSequence == UInt32.max {
            invalidate()
        }
        let interval = profile.frameInterval
        if !replay, let due = nextInputTime, timestamp < due - 0.001 {
            if timestamp > last { scheduleTrailingRefresh(after: due - timestamp) }
            return
        }
        guard framesInFlight < 2 else {
            scheduleTrailingRefresh(after: interval)
            return
        }
        if session == nil, !createSession(width: size.width, height: size.height) {
            fail()
            return
        }
        guard let session, let buffer = scaled(frame.buffer, using: session) else {
            fail()
            return
        }

        var presentationTime = frame.time
        if replay, let previous = lastInputTime, presentationTime <= previous {
            presentationTime = CMTimeAdd(previous, CMTime(value: 1, timescale: 600_000))
        }
        cancelTrailingRefresh()
        // Preserve the sampling phase: a 30 Hz source at a 20 fps target
        // alternates between one and two capture ticks instead of dropping to 15.
        // Following a longer stall, start a fresh interval without a catch-up burst.
        if !replay || timestamp > last {
            let due = nextInputTime ?? timestamp
            nextInputTime = (timestamp >= due + interval ? timestamp : due) + interval
        }
        lastInputTime = presentationTime
        let force = needsKeyFrame || timestamp - (lastKeyRequestTime ?? -.infinity) >= 1
        let properties = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        if force { lastKeyRequestTime = timestamp }
        needsKeyFrame = false
        replayRequested = false
        nextSequence += 1
        let sequence = nextSequence
        let epoch = self.epoch
        framesInFlight += 1
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: presentationTime,
            duration: profile.frameDuration,
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            let output = EncodedFrame(status: status, sample: sample)
            self?.queue.async { [weak self] in self?.complete(output, sequence: sequence, epoch: epoch) }
        }
        if status != noErr {
            framesInFlight -= 1
            fail()
        }
    }

    private func scheduleTrailingRefresh(after delay: TimeInterval) {
        guard trailingRefresh == nil else { return }
        // Normally the next capture tick supplies a newer eligible picture. If
        // capture instead goes idle, deliver the last change (such as a typed letter).
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.trailingRefresh = nil
            self.replayRequested = true
            self.replayIfRequested()
        }
        trailingRefresh = work
        queue.asyncAfter(deadline: .now() + delay + 1.0 / Double(profile.quality.framesPerSecond), execute: work)
    }

    private func cancelTrailingRefresh() {
        trailingRefresh?.cancel()
        trailingRefresh = nil
    }

    private func complete(_ frame: EncodedFrame, sequence: UInt32, epoch: UInt64) {
        guard self.epoch == epoch else { return }
        framesInFlight -= 1
        defer { replayIfRequested() }
        guard frame.status == noErr else {
            fail()
            return
        }
        guard let sample = frame.sample, let payload = packet(sample, sequence: sequence)?.makeData() else {
            needsKeyFrame = true
            return
        }
        onPacket(payload)
    }

    private func createSession(width: Int, height: Int) -> Bool {
        let attributes = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: attributes,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created
        )
        guard status == noErr, let created else { return false }
        let properties = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: realtimeProfile(for: created),
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1
        ] as CFDictionary
        guard VTSessionSetProperties(created, propertyDictionary: properties) == noErr,
              VTSessionSetProperties(created, propertyDictionary: rateProperties(width: width, height: height)) == noErr else {
            VTCompressionSessionInvalidate(created)
            return false
        }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        guard VTCompressionSessionPrepareToEncodeFrames(created) == noErr else {
            VTCompressionSessionInvalidate(created)
            return false
        }
        self.width = width
        self.height = height
        streamID = UInt64.random(in: 1...UInt64.max)
        session = created
        return true
    }

    private func rateProperties(width: Int, height: Int) -> CFDictionary {
        // Retain the desktop detail budget at 30 fps; at lower rates, fewer pictures
        // consume proportionally less bandwidth at the same target bits per picture.
        let fullRate = min(profile.quality.maximumBitRate, max(240_000, width * height * 10))
        let bitrate = Int((Double(fullRate) * profile.framesPerSecond / Double(profile.quality.framesPerSecond)).rounded())
        return [
            kVTCompressionPropertyKey_ExpectedFrameRate: profile.framesPerSecond,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: max(1, Int(profile.framesPerSecond.rounded(.up)))
        ] as CFDictionary
    }

    private func realtimeProfile(for session: VTCompressionSession) -> CFString {
        // High-profile software encoders may wait for more source frames than
        // our two-frame latency budget, even with frame reordering disabled.
        guard #available(iOS 17.4, *) else { return kVTProfileLevel_H264_Baseline_AutoLevel }
        var flag: Unmanaged<CFBoolean>?
        let status = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                           allocator: kCFAllocatorDefault, valueOut: &flag)
        guard status == noErr, let flag, CFBooleanGetValue(flag.takeRetainedValue()) else {
            return kVTProfileLevel_H264_Baseline_AutoLevel
        }
        return kVTProfileLevel_H264_High_AutoLevel
    }

    private func scaled(_ source: CVPixelBuffer, using session: VTCompressionSession) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(source) == width, CVPixelBufferGetHeight(source) == height { return source }
        if scaler == nil {
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &scaler) == noErr
            else { return nil }
        }
        guard let scaler else { return nil }
        var buffer: CVPixelBuffer?
        if let pool = VTCompressionSessionGetPixelBufferPool(session) {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        } else {
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        }
        guard let buffer, VTPixelTransferSessionTransferImage(scaler, from: source, to: buffer) == noErr else { return nil }
        return buffer
    }

    private func packet(_ sample: CMSampleBuffer, sequence: UInt32) -> GuestVideoPacket? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let count = CMBlockBufferGetDataLength(block)
        guard count > 0, count <= GuestVideoPacket.maximumPacketBytes - 32 else { return nil }
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!)
        }
        guard status == noErr else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        var sps = Data()
        var pps = Data()
        if isKey {
            guard let format = CMSampleBufferGetFormatDescription(sample),
                  let first = parameterSet(0, from: format), let second = parameterSet(1, from: format) else {
                return nil
            }
            sps = first
            pps = second
        }
        return GuestVideoPacket(streamID: streamID, sequence: sequence, width: width, height: height,
                                sps: sps, pps: pps, accessUnit: bytes, cursorMode: cursorMode)
    }

    private func parameterSet(_ index: Int, from format: CMVideoFormatDescription) -> Data? {
        var bytes: UnsafePointer<UInt8>?
        var count = 0
        var parameters = 0
        var header: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &count,
            parameterSetCountOut: &parameters, nalUnitHeaderLengthOut: &header
        )
        guard status == noErr, parameters == 2, header == 4, let bytes, (1...1024).contains(count) else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private func fail() {
        invalidate()
        failed = true
        onError(Failure.unavailable)
    }

    private func invalidate() {
        epoch &+= 1
        cancelTrailingRefresh()
        if let session { VTCompressionSessionInvalidate(session) }
        if let scaler { VTPixelTransferSessionInvalidate(scaler) }
        session = nil
        scaler = nil
        width = 0
        height = 0
        nextSequence = 0
        framesInFlight = 0
        lastInputTime = nil
        nextInputTime = nil
        lastKeyRequestTime = nil
        needsKeyFrame = true
        replayRequested = false
    }
}

/// Decodes ordered H.264 packets off-main with a bounded queue. Only verified
/// keyframes can open or re-open a decompression session.
final class GuestVideoDecoder: @unchecked Sendable {
    private final class DecodedFrame: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?

        func set(_ value: CVPixelBuffer?) { lock.withLock { buffer = value } }
        var pixelBuffer: CVPixelBuffer? { lock.withLock { buffer } }
    }

    private struct Format {
        let width: Int
        let height: Int
        let sps: Data
        let pps: Data
        let description: CMVideoFormatDescription
        let session: VTDecompressionSession
    }

    private let queue = DispatchQueue(label: "dev.hideden.jika.guest-video.decode", qos: .userInitiated)
    private let intake = NSLock()
    private var pending = 0
    private var generation: UInt64 = 0
    private var overflowQueued = false
    private let onImage: @Sendable (CGImage, GuestCursorMode) -> Void
    private let onNeedsKeyFrame: @Sendable () -> Void

    private var format: Format?
    private var streamID: UInt64?
    private var retiredStreams: [UInt64] = []
    private var lastSequence: UInt32 = 0
    private var lastRequest: ContinuousClock.Instant?

    init(onImage: @escaping @Sendable (CGImage, GuestCursorMode) -> Void,
         onNeedsKeyFrame: @escaping @Sendable () -> Void = {}) {
        self.onImage = onImage
        self.onNeedsKeyFrame = onNeedsKeyFrame
    }

    deinit {
        if let format { VTDecompressionSessionInvalidate(format.session) }
    }

    func decode(_ packet: Data) {
        guard packet.count <= GuestVideoPacket.maximumPacketBytes else { return }
        intake.withLock {
            guard !overflowQueued else { return }
            guard pending < 4 else {
                overflowQueued = true
                generation &+= 1
                let attempt = generation
                queue.async {
                    guard self.isCurrent(attempt) else { return }
                    self.discardReferences()
                    self.intake.withLock {
                        if self.generation == attempt { self.overflowQueued = false }
                    }
                    self.requestKeyFrame(for: attempt)
                }
                return
            }
            let attempt = generation
            pending += 1
            queue.async {
                defer { self.intake.withLock { self.pending -= 1 } }
                guard self.isCurrent(attempt) else { return }
                self.decodePacket(packet, attempt: attempt)
            }
        }
    }

    func reset() {
        intake.withLock {
            generation &+= 1
            overflowQueued = false
            queue.async {
                self.discardReferences()
                self.streamID = nil
                self.retiredStreams.removeAll(keepingCapacity: true)
                self.lastSequence = 0
                self.lastRequest = nil
            }
        }
    }

    private func isCurrent(_ attempt: UInt64) -> Bool {
        intake.withLock { generation == attempt }
    }

    private func decodePacket(_ data: Data, attempt: UInt64) {
        guard let packet = GuestVideoPacket.parse(data) else {
            discardReferences()
            requestKeyFrame(for: attempt)
            return
        }
        if streamID != packet.streamID {
            guard !retiredStreams.contains(packet.streamID) else { return }
            guard packet.isKeyFrame else {
                requestKeyFrame(for: attempt)
                return
            }
            discardReferences()
            if let streamID {
                if retiredStreams.count == 8 { retiredStreams.removeFirst() }
                retiredStreams.append(streamID)
            }
            streamID = packet.streamID
            lastSequence = 0
        }
        guard packet.sequence > lastSequence else { return }
        if lastSequence != 0, packet.sequence - lastSequence != 1 { discardReferences() }
        lastSequence = packet.sequence
        if packet.isKeyFrame, !configure(for: packet) {
            discardReferences()
            requestKeyFrame(for: attempt)
            return
        }
        guard let format, format.width == packet.width, format.height == packet.height,
              let sample = sampleBuffer(for: packet, format: format.description),
              let image = image(from: sample, format: format) else {
            discardReferences()
            requestKeyFrame(for: attempt)
            return
        }
        if isCurrent(attempt) { onImage(image, packet.cursorMode) }
    }

    private func configure(for packet: GuestVideoPacket) -> Bool {
        if let format, format.width == packet.width, format.height == packet.height,
           format.sps == packet.sps, format.pps == packet.pps { return true }
        discardReferences()
        var description: CMFormatDescription?
        let status = packet.sps.withUnsafeBytes { sps in
            packet.pps.withUnsafeBytes { pps in
                let pointers = [sps.bindMemory(to: UInt8.self).baseAddress!,
                                pps.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description, verifiedDescription(description, matches: packet) else { return false }
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &session
        ) == noErr, let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = Format(width: packet.width, height: packet.height, sps: packet.sps, pps: packet.pps,
                        description: description, session: session)
        return true
    }

    private func verifiedDescription(_ description: CMVideoFormatDescription, matches packet: GuestVideoPacket) -> Bool {
        let coded = CMVideoFormatDescriptionGetDimensions(description)
        let width = Int(coded.width)
        let height = Int(coded.height)
        if width == packet.width, height == packet.height { return true }
        // A codec may pad to macroblock dimensions. CoreMedia verifies the
        // cropped display size before VideoToolbox allocates decoded frames.
        let aperture = CMVideoFormatDescriptionGetCleanAperture(description, originIsAtTopLeft: true)
        return (packet.width...((packet.width + 15) & ~15)).contains(width) &&
            (packet.height...((packet.height + 15) & ~15)).contains(height) &&
            aperture.width == CGFloat(packet.width) && aperture.height == CGFloat(packet.height) &&
            CGRect(x: 0, y: 0, width: width, height: height).contains(aperture)
    }

    private func sampleBuffer(for packet: GuestVideoPacket, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let length = packet.accessUnit.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = packet.accessUnit.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }
        let fps = GuestVideoQuality.high.framesPerSecond
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps),
                                        presentationTimeStamp: CMTime(value: Int64(packet.sequence), timescale: fps),
                                        decodeTimeStamp: .invalid)
        var size = length
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample
        )
        return status == noErr ? sample : nil
    }

    private func image(from sample: CMSampleBuffer, format: Format) -> CGImage? {
        let decoded = DecodedFrame()
        // Synchronous decode on the private worker bounds the pixel buffers
        // in flight, and delivers the callback before the call returns.
        let status = VTDecompressionSessionDecodeFrame(
            format.session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { status, _, buffer, _, _ in
            if status == noErr { decoded.set(buffer) }
        }
        guard status == noErr, let output = decoded.pixelBuffer else { return nil }
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(output, options: nil, imageOut: &image) == noErr,
              let image else { return nil }
        if image.width == format.width, image.height == format.height { return image }
        let aperture = CMVideoFormatDescriptionGetCleanAperture(format.description, originIsAtTopLeft: true)
        guard aperture.width == CGFloat(format.width), aperture.height == CGFloat(format.height),
              CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(aperture) else { return nil }
        return image.cropping(to: aperture)
    }

    private func discardReferences() {
        if let format { VTDecompressionSessionInvalidate(format.session) }
        format = nil
    }

    private func requestKeyFrame(for attempt: UInt64) {
        guard isCurrent(attempt) else { return }
        let now = ContinuousClock.now
        if let lastRequest, now - lastRequest < .milliseconds(500) { return }
        lastRequest = now
        onNeedsKeyFrame()
    }
}
