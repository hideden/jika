import AVFoundation
#if os(macOS)
import AppKit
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

struct ScreenAudioPacket {
    let sequence: UInt32
    let data: Data
}

private enum ScreenAudioError: Error {
    case unavailable, encoding, decoding
}

#if os(macOS)
@MainActor
final class ScreenSystemAudioCapture {
    private static let streams = NSHashTable<ScreenSystemAudioCapture>.weakObjects()
    private static var microphoneRendererPIDs = Set<pid_t>()
    private var displayID: CGDirectDisplayID?
    private var launchObserver: NSObjectProtocol?
    private var onFilterFailure: (@MainActor (Error) -> Void)?
    private var filterUpdate: Task<Void, Error>?
    private var startingStream: Task<Void, Error>?
    private var generation = UUID()
    private var activeStream: SCStream?
    private var output: ScreenAudioOutput?
    private var delivery: Task<Void, Never>?

    /// A helper may not appear in SCShareableContent at all. Include only known
    /// other apps so a newly launched renderer can never slip into the return audio.
    static func excludeMicrophoneRenderer(_ pid: pid_t) async throws {
        microphoneRendererPIDs.insert(pid)
        for capture in streams.allObjects {
            try await capture.updateAudioFilter()
        }
    }

    static func microphoneRendererStopped(_ pid: pid_t) {
        microphoneRendererPIDs.remove(pid)
        if microphoneRendererPIDs.isEmpty {
            for capture in streams.allObjects where capture.launchObserver != nil { capture.refreshAudioFilter() }
        }
    }

    private static func otherAppsFilter(_ display: SCDisplay, _ apps: [SCRunningApplication]) throws -> SCContentFilter {
        let others = apps.filter {
            !microphoneRendererPIDs.contains($0.processID) && $0.processID != getpid() && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        guard !others.isEmpty else { throw ScreenAudioError.unavailable }
        return SCContentFilter(display: display, including: others, exceptingWindows: [])
    }

    private func updateAudioFilter() async throws {
        guard let stream = activeStream, let displayID else { return }
        let previous = filterUpdate
        // Serialize restores with new sessions. A pending full-display update must
        // finish before any new renderer is allowed to submit microphone samples.
        let update = Task { @MainActor [weak self] in
            _ = await previous?.result
            guard let self, self.activeStream === stream else { return }
            _ = await self.startingStream?.result
            guard self.activeStream === stream else { return }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard self.activeStream === stream else { return }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw ScreenAudioError.unavailable }
            if Self.microphoneRendererPIDs.isEmpty {
                try await stream.updateContentFilter(SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []))
                self.removeLaunchObserver()
            } else {
                self.observeAppLaunches()
                try await stream.updateContentFilter(Self.otherAppsFilter(display, content.applications))
            }
        }
        filterUpdate = update
        try await update.value
    }

    private func refreshAudioFilter() {
        let id = generation
        Task { @MainActor [weak self] in
            guard let self, self.generation == id else { return }
            do { try await self.updateAudioFilter() }
            catch { if self.generation == id { self.onFilterFailure?(error) } }
        }
    }

    private func removeLaunchObserver() {
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        launchObserver = nil
    }

    private func observeAppLaunches() {
        guard launchObserver == nil else { return }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshAudioFilter() }
        }
    }

    func start(displayID: CGDirectDisplayID, onPacket: @escaping @MainActor (ScreenAudioPacket) async throws -> Void,
               onFailure: @escaping @MainActor (Error) -> Void) async throws {
        stop()
        let id = generation
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard id == generation, !Task.isCancelled else { throw CancellationError() }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenAudioError.unavailable
        }
        let filter: SCContentFilter
        if !Self.microphoneRendererPIDs.isEmpty {
            filter = try Self.otherAppsFilter(display, content.applications)
            observeAppLaunches()
        } else {
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = Int(ScreenAudioFormat.sampleRate)
        configuration.channelCount = 2
        // The existing video recorder owns screen frames. This stream has only an audio output.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let output = ScreenAudioOutput()
        let packets = output.packets.stream
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
        self.output = output
        self.displayID = displayID
        self.onFilterFailure = onFailure
        activeStream = stream
        Self.streams.add(self)
        let starting = Task { try await stream.startCapture() }
        startingStream = starting
        do {
            try await starting.value
        } catch {
            if generation == id { stop() }
            throw error
        }
        // stop() can be called while ScreenCaptureKit is starting.
        guard generation == id, !Task.isCancelled else {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        startingStream = nil
        delivery = Task { [weak self] in
            do {
                for try await packet in packets {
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
        Self.streams.remove(self)
        filterUpdate = nil
        startingStream = nil
        removeLaunchObserver()
        onFilterFailure = nil
        displayID = nil
        delivery?.cancel()
        delivery = nil
        output?.packets.continuation.finish()
        output = nil
        if let stream = activeStream {
            activeStream = nil
            Task { try? await stream.stopCapture() }
        }
    }

    deinit {
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        delivery?.cancel()
        output?.packets.continuation.finish()
        if let stream = activeStream {
            Task { try? await stream.stopCapture() }
        }
    }
}

/// A single producer on the capture queue. Number before bufferingNewest can
/// evict a frame, and keep the same clock if a format change replaces the encoder.
final class ScreenAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "dev.hideden.jika.screen-audio.encode")
    let packets = AsyncThrowingStream<ScreenAudioPacket, Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
    private var encoder: ScreenSystemAudioEncoder?
    private var sequence: UInt32 = 0

    func yield(_ data: Data) {
        sequence &+= 1
        packets.continuation.yield(ScreenAudioPacket(sequence: sequence, data: data))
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
                try encoder?.append(buffers, frames: sample.numSamples, emit: yield)
            }
        } catch {
            packets.continuation.finish(throwing: error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        packets.continuation.finish(throwing: error)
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

    func reset() { converter.reset() }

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
    private static var listeners: [UUID: () -> Void] = [:]
    private(set) static weak var duplexEngine: AVAudioEngine?
    private static var freePlayers = [AVAudioPlayerNode]()
    private static var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private static let options: AVAudioSession.CategoryOptions = [.mixWithOthers]

    static func acquire(_ listener: UUID, resetEngine: @escaping () -> Void = {}) throws {
        guard listeners[listener] == nil else { return }
        listeners[listener] = resetEngine
        do { try updateCategory() } catch {
            listeners.removeValue(forKey: listener)
            throw error
        }
    }

    static func release(_ listener: UUID) {
        if listeners.removeValue(forKey: listener) != nil { try? updateCategory() }
    }

    static func resetPlaybackEngines() { listeners.values.forEach { $0() } }

    // Build the playback branch before voice processing starts. Enabling listening
    // later, or restarting the listener during a route change, reuses the same nodes.
    static func prepareDuplexPlayback(on engine: AVAudioEngine) {
        duplexEngine = engine
        freePlayers = (0...listeners.count).map { _ in attachPlayer(to: engine) }
    }

    static func takeDuplexPlayer() -> AVAudioPlayerNode? {
        guard let duplexEngine else { return nil }
        return freePlayers.popLast() ?? attachPlayer(to: duplexEngine)
    }

    static func returnDuplexPlayer(_ player: AVAudioPlayerNode) {
        if let duplexEngine, player.engine === duplexEngine { freePlayers.append(player) }
    }

    static func endDuplexPlayback(on engine: AVAudioEngine) {
        guard duplexEngine === engine else { return }
        resetPlaybackEngines()
        freePlayers.removeAll()
        duplexEngine = nil
    }

    private static func attachPlayer(to engine: AVAudioEngine) -> AVAudioPlayerNode {
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: ScreenAudioFormat.pcm)
        return player
    }

    // Dictation and microphone forwarding temporarily own the same audio session.
    static func recordingDidRestoreSession() {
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
    private var engine: AVAudioEngine?
    private var scheduler: ScreenAudioScheduler?

    #if os(iOS)
    private let listenerID = UUID()
    private var borrowedPlayer: AVAudioPlayerNode?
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

    func play(_ packet: ScreenAudioPacket) throws {
        #if os(iOS)
        guard !interrupted else { return }
        // During hardware format renegotiation, only the capture owner restarts I/O.
        if let shared = ScreenAudioPlaybackSession.duplexEngine, !shared.isRunning { return }
        #endif
        if engine?.isRunning != true { try startEngine() }
        scheduler?.enqueue(packet)
    }

    private func startEngine() throws {
        stopEngine()
        #if os(iOS)
        try ScreenAudioPlaybackSession.acquire(listenerID) { [weak self] in self?.stopEngine() }
        if let player = ScreenAudioPlaybackSession.takeDuplexPlayer() {
            borrowedPlayer = player
            self.engine = player.engine
            self.scheduler = try ScreenAudioScheduler(player: player)
            return
        }
        #endif
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let scheduler = try ScreenAudioScheduler(player: player)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: ScreenAudioFormat.pcm)
        try engine.start()
        self.engine = engine
        self.scheduler = scheduler
    }

    private func stopEngine() {
        scheduler?.stop()
        scheduler = nil
        #if os(iOS)
        if let borrowedPlayer {
            ScreenAudioPlaybackSession.returnDuplexPlayer(borrowedPlayer)
            self.borrowedPlayer = nil
        } else {
            engine?.stop()
        }
        #else
        engine?.stop()
        #endif
        engine = nil
    }

    func stop() {
        stopEngine()
        #if os(iOS)
        ScreenAudioPlaybackSession.release(listenerID)
        #endif
    }
}
