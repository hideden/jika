import AVFoundation
#if os(macOS)
import ScreenCaptureKit
#endif

/// A screen audio message carries one 20 ms stereo Opus packet.
enum ScreenAudioFormat {
    static let sampleRate = 48_000.0
    static let frames: AVAudioFrameCount = 960
    static let maxPayload = 1276
    static let pcm = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    static let opus: AVAudioFormat = {
        var description = AudioStreamBasicDescription()
        description.mFormatID = kAudioFormatOpus
        description.mSampleRate = sampleRate
        description.mChannelsPerFrame = 2
        description.mFramesPerPacket = frames
        return AVAudioFormat(streamDescription: &description)!
    }()
}

private enum ScreenAudioError: Error {
    case unavailable, encoding, decoding
}

#if os(macOS)
@MainActor
final class ScreenSystemAudioCapture {
    private var generation = UUID()
    private var activeStream: SCStream?
    private var output: ScreenAudioOutput?
    private var delivery: Task<Void, Never>?

    func start(displayID: CGDirectDisplayID, onPacket: @escaping @MainActor (Data) async throws -> Void,
               onFailure: @escaping @MainActor (Error) -> Void) async throws {
        stop()
        let id = generation
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard id == generation, !Task.isCancelled else { throw CancellationError() }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenAudioError.unavailable
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = Int(ScreenAudioFormat.sampleRate)
        configuration.channelCount = 2
        // The existing video recorder owns screen frames. This stream has only an audio output.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let packets = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
        let output = ScreenAudioOutput(continuation: packets.continuation)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
        self.output = output
        do {
            try await stream.startCapture()
        } catch {
            if generation == id { stop() }
            throw error
        }
        // stop() can be called while ScreenCaptureKit is starting.
        guard generation == id, !Task.isCancelled else {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        activeStream = stream
        delivery = Task { [weak self] in
            do {
                for try await packet in packets.stream {
                    guard self?.generation == id, !Task.isCancelled else { return }
                    try await onPacket(packet)
                }
            } catch {
                guard self?.generation == id, !Task.isCancelled else { return }
                self?.stop()
                onFailure(error)
            }
        }
    }

    func stop() {
        generation = UUID()
        delivery?.cancel()
        delivery = nil
        output?.continuation.finish()
        output = nil
        if let stream = activeStream {
            activeStream = nil
            Task { try? await stream.stopCapture() }
        }
    }

    deinit {
        delivery?.cancel()
        output?.continuation.finish()
        if let stream = activeStream {
            Task { try? await stream.stopCapture() }
        }
    }
}

private final class ScreenAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "dev.hideden.jika.screen-audio.encode")
    let continuation: AsyncThrowingStream<Data, Error>.Continuation
    // ScreenCaptureKit delivers audio serially on queue.
    private var encoder: ScreenSystemAudioEncoder?

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, sample.numSamples > 0,
              let description = sample.formatDescription else { return }
        do {
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            if encoder?.inputFormat != format {
                encoder = try ScreenSystemAudioEncoder(inputFormat: format)
            }
            try sample.withAudioBufferList { buffers, _ in
                try encoder?.append(buffers, frames: sample.numSamples) { continuation.yield($0) }
            }
        } catch {
            continuation.finish(throwing: error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        continuation.finish(throwing: error)
    }
}

/// Accepts arbitrary capture buffer sizes and supplies one complete PCM frame to the codec.
final class ScreenSystemAudioEncoder {
    let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let staging: AVAudioPCMBuffer
    private var filled = 0

    init(inputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        guard inputFormat.sampleRate == ScreenAudioFormat.sampleRate, inputFormat.channelCount == 2,
              inputFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              let converter = AVAudioConverter(from: inputFormat, to: ScreenAudioFormat.opus),
              let staging = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: ScreenAudioFormat.frames)
        else { throw ScreenAudioError.unavailable }
        self.converter = converter
        self.staging = staging
        converter.primeMethod = .none
        converter.bitRate = 96_000
        staging.frameLength = ScreenAudioFormat.frames
    }

    func append(_ source: UnsafeMutableAudioBufferListPointer, frames: Int,
                emit: (Data) -> Void) throws {
        let destination = UnsafeMutableAudioBufferListPointer(staging.mutableAudioBufferList)
        let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
        let capacity = Int(staging.frameCapacity)
        guard bytesPerFrame > 0, frames > 0, source.count == destination.count,
              source.allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) / bytesPerFrame >= frames })
        else { throw ScreenAudioError.encoding }
        var offset = 0
        while offset < frames {
            let count = min(capacity - filled, frames - offset)
            for index in source.indices {
                destination[index].mData!.advanced(by: filled * bytesPerFrame).copyMemory(
                    from: source[index].mData!.advanced(by: offset * bytesPerFrame), byteCount: count * bytesPerFrame)
            }
            filled += count
            offset += count
            if filled == capacity {
                try encode(emit: emit)
                filled = 0
            }
        }
    }

    private func encode(emit: (Data) -> Void) throws {
        let output = AVAudioCompressedBuffer(format: ScreenAudioFormat.opus, packetCapacity: 1,
                                             maximumPacketSize: ScreenAudioFormat.maxPayload)
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            status.pointee = supplied ? .noDataNow : .haveData
            if supplied { return nil }
            supplied = true
            return self.staging
        }
        guard status != .error else { throw error ?? ScreenAudioError.encoding as NSError }
        guard output.packetCount == 1, output.byteLength > 0 else { return }
        emit(Data(bytes: output.data, count: Int(output.byteLength)))
    }
}
#endif

final class ScreenSystemAudioDecoder {
    private let converter: AVAudioConverter

    init() throws {
        guard let converter = AVAudioConverter(from: ScreenAudioFormat.opus, to: ScreenAudioFormat.pcm)
        else { throw ScreenAudioError.unavailable }
        self.converter = converter
        converter.primeMethod = .none
    }

    func decode(_ packet: Data) throws -> AVAudioPCMBuffer? {
        let bytes = packet.count
        guard bytes > 0, bytes <= ScreenAudioFormat.maxPayload else { return nil }
        let input = AVAudioCompressedBuffer(format: ScreenAudioFormat.opus, packetCapacity: 1, maximumPacketSize: bytes)
        packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: bytes) }
        input.byteLength = UInt32(bytes)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: ScreenAudioFormat.frames, mDataByteSize: input.byteLength)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: ScreenAudioFormat.pcm, frameCapacity: ScreenAudioFormat.frames)
        else { throw ScreenAudioError.decoding }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, status in
            status.pointee = supplied ? .noDataNow : .haveData
            if supplied { return nil }
            supplied = true
            return input
        }
        guard status != .error else { throw error ?? ScreenAudioError.decoding as NSError }
        return pcm.frameLength > 0 ? pcm : nil
    }
}

#if os(iOS)
@MainActor
enum ScreenAudioPlaybackSession {
    private static var listeners = Set<UUID>()
    private static var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private static let options: AVAudioSession.CategoryOptions = [.mixWithOthers]

    static func acquire(_ listener: UUID) throws {
        guard listeners.insert(listener).inserted else { return }
        do { try updateCategory() } catch {
            listeners.remove(listener)
            throw error
        }
    }

    static func release(_ listener: UUID) {
        if listeners.remove(listener) != nil { try? updateCategory() }
    }

    // Dictation temporarily owns the same session and restores its previous
    // category when it finishes, even if listening started or stopped meanwhile.
    static func dictationDidRestoreSession() {
        try? updateCategory()
        if !listeners.isEmpty, AVAudioSession.sharedInstance().category == .playback {
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    private static func updateCategory() throws {
        let session = AVAudioSession.sharedInstance()
        if listeners.isEmpty {
            guard let previous, session.category != .playAndRecord else { return }
            self.previous = nil
            if session.category == .playback, session.mode == .default, session.categoryOptions == options {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                try session.setCategory(previous.0, mode: previous.1, options: previous.2)
            }
        } else if session.category == .soloAmbient || session.category == .ambient {
            let settings = (session.category, session.mode, session.categoryOptions)
            try session.setCategory(.playback, mode: .default, options: options)
            previous = settings
        }
    }
}
#endif

@MainActor
final class ScreenSystemAudioPlayer {
    private var decoder: ScreenSystemAudioDecoder?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var queued = 0
    private var generation = UUID()

    #if os(iOS)
    private let listenerID = UUID()
    private var interrupted = false
    private var interruptionObserver: NSObjectProtocol?

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            MainActor.assumeIsolated {
                self?.interrupted = type == .began
                if type == .began { self?.stopEngine() }
            }
        }
    }

    deinit {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        let id = listenerID
        Task { @MainActor in ScreenAudioPlaybackSession.release(id) }
    }
    #endif

    func play(_ packet: Data) throws {
        #if os(iOS)
        guard !interrupted else { return }
        #endif
        if decoder == nil { decoder = try ScreenSystemAudioDecoder() }
        guard let pcm = try decoder?.decode(packet) else { return }
        if engine?.isRunning != true { try startEngine() }
        guard let player else { return }

        // Drop buffered history after a burst and resume close to live audio.
        if queued >= 6 {
            generation = UUID()
            player.stop()
            queued = 0
        }
        queued += 1
        let id = generation
        player.scheduleBuffer(pcm, completionCallbackType: .dataConsumed) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == id else { return }
                self.queued -= 1
            }
        }
        if !player.isPlaying, queued >= 2 { player.play() }
    }

    private func startEngine() throws {
        stopEngine()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: ScreenAudioFormat.pcm)
        #if os(iOS)
        try ScreenAudioPlaybackSession.acquire(listenerID)
        #endif
        try engine.start()
        self.engine = engine
        self.player = player
    }

    private func stopEngine() {
        generation = UUID()
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        queued = 0
    }

    func stop() {
        stopEngine()
        decoder = nil
        #if os(iOS)
        ScreenAudioPlaybackSession.release(listenerID)
        #endif
    }
}
