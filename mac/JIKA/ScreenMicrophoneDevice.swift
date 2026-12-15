import AVFoundation
import CoreAudio
import CryptoKit
import Darwin

/// Local helper framing only. Preserve the wire sequence across the pipe and
/// reject bytes left in the kernel if the helper was suspended. Both processes
/// use the same Mac monotonic clock; no peer clock synchronization is needed.
enum ScreenMicrophonePipe {
    static let size = 12 + ScreenMicrophonePCM.packetBytes

    static func encode(_ packet: ScreenAudioPacket,
                       now: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) -> Data {
        var data = Data(capacity: size)
        withUnsafeBytes(of: now) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: packet.sequence) { data.append(contentsOf: $0) }
        data.append(packet.data)
        return data
    }

    static func decode(_ data: Data,
                       now: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) -> ScreenAudioPacket? {
        guard data.count == size else { return nil }
        return data.withUnsafeBytes { bytes in
            let arrival = bytes.loadUnaligned(as: UInt64.self)
            guard now &- arrival < 400_000_000 else { return nil }
            let sequence = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            return ScreenAudioPacket(sequence: sequence, data: Data(data.dropFirst(12)))
        }
    }
}

/// A tap covers a whole audio process. Run the phone renderer in a separate instance
/// of the signed binary so terminal bells and other JIKA sessions never enter the mic.
@MainActor
final class ScreenMicrophoneDevice: ScreenMicrophoneOutput {
    static var deviceUID: String { ScreenMicrophoneHAL.uid }
    var onFailure: (() -> Void)?

    private var worker: Process?
    private var input: FileHandle?
    private var readyForSamples = false
    private var pending = [Data]()
    private var offset = 0
    private var retry: Task<Void, Never>?

    func start() async throws {
        guard #available(macOS 14.2, *), worker == nil, let url = Bundle.main.executableURL else {
            throw ScreenMicrophoneError.unavailable
        }
        let process = Process()
        let samples = Pipe()
        let ready = Pipe()
        process.executableURL = url
        process.arguments = [ScreenMicrophoneRenderer.argument]
        process.standardInput = samples
        process.standardOutput = ready
        // Dropping a late packet is preferable to blocking the screen control path.
        let sink = samples.fileHandleForWriting
        let source = ready.fileHandleForReading
        guard fcntl(sink.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(sink.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(source.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw ScreenMicrophoneError.unavailable
        }
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in
                ScreenSystemAudioCapture.microphoneRendererStopped(ended.processIdentifier)
                guard let self, self.worker === ended, self.readyForSamples else { return }
                GuestDiagnostics.record("host.microphone.renderer.exit status=\(ended.terminationStatus)")
                self.stop()
                self.onFailure?()
            }
        }
        try process.run()
        worker = process
        input = sink
        do {
            try await ScreenSystemAudioCapture.excludeMicrophoneRenderer(process.processIdentifier)
            // Only an explicit, active screen mic session may publish the device.
            guard worker === process, !Task.isCancelled else { throw CancellationError() }
            var begin: UInt8 = 1
            guard Darwin.write(sink.fileDescriptor, &begin, 1) == 1 else { throw ScreenMicrophoneError.unavailable }
            let deadline = ContinuousClock.now + .seconds(5)
            var reply: UInt32 = 0
            var published = false
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                guard worker === process else { throw CancellationError() }
                if !published {
                    let bytes = Darwin.read(source.fileDescriptor, &reply, MemoryLayout.size(ofValue: reply))
                    if bytes == MemoryLayout<UInt32>.size {
                        guard reply == 0 else { throw ScreenMicrophoneError(rawValue: reply) ?? .unavailable }
                        published = true
                    } else if bytes != -1 || (errno != EAGAIN && errno != EINTR) {
                        throw ScreenMicrophoneError.unavailable
                    }
                }
                // HAL object IDs are process-local. Wait for our own view of the device, too.
                if published {
                    guard process.isRunning else { throw ScreenMicrophoneError.unavailable }
                    let device = ScreenMicrophoneHAL.object(kAudioHardwarePropertyTranslateUIDToDevice, uid: Self.deviceUID)
                    if device != kAudioObjectUnknown, ScreenMicrophoneHAL.hasInputChannels(device) {
                        readyForSamples = true
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ScreenMicrophoneError.timeout
        } catch {
            if worker === process { stop() }
            throw error
        }
    }

    func enqueue(_ packet: ScreenAudioPacket) {
        guard readyForSamples, packet.data.count == ScreenMicrophonePCM.packetBytes else { return }
        // A two-second burst is larger than a typical pipe. Finish a partial
        // write even on overflow so the helper never loses packet boundaries.
        if pending.count == ScreenAudioTiming.capacity { pending.remove(at: offset == 0 ? 0 : 1) }
        pending.append(ScreenMicrophonePipe.encode(packet))
        if retry == nil { flush() }
    }

    private func flush() {
        guard let input else { return }
        while let head = pending.first {
            let n = head.withUnsafeBytes {
                Darwin.write(input.fileDescriptor, $0.baseAddress!.advanced(by: offset), $0.count - offset)
            }
            if n > 0 {
                offset += n
                if offset == head.count {
                    pending.removeFirst()
                    offset = 0
                }
            } else if n < 0 && (errno == EAGAIN || errno == EINTR) {
                retry = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(4)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.retry = nil
                    self.flush()
                }
                return
            } else {
                let failed = worker
                onFailure?()
                if worker === failed { stop() }
                return
            }
        }
    }

    func stop() {
        worker = nil
        readyForSamples = false
        retry?.cancel()
        retry = nil
        pending.removeAll()
        offset = 0
        try? input?.close()
        input = nil
    }

    static func cleanUpAbandonedDevice() {
        guard #available(macOS 14.2, *),
              UserDefaults.standard.bool(forKey: ScreenMicrophoneHAL.cleanupKey),
              let lease = ScreenMicrophoneHAL.acquireLease() else { return }
        defer { close(lease) }
        ScreenMicrophoneHAL.removeStaleObjects()
    }
}

// A single atomic word on the renderer's readiness pipe. Zero indicates success.
enum ScreenMicrophoneError: UInt32, Error {
    case unavailable = 1, busy, permission, output, process, muteTap, tap, aggregate, input, timeout

    var reason: String {
        switch self {
        case .busy: "busy"
        case .permission: "permission"
        case .timeout: "timeout"
        default: "device"
        }
    }

    static func check(_ status: OSStatus, at stage: Self) throws {
        guard status != noErr else { return }
        if status == kAudioDevicePermissionsError || status == OSStatus(permErr) { throw Self.permission }
        throw stage
    }
}

private enum ScreenMicrophoneHAL {
    static let uid = "\(Bundle.main.bundleIdentifier ?? "dev.hideden.jika-mac").screen-microphone.\(getuid())"
    static let cleanupKey = "screenMicrophone.halNeedsCleanup"
    static let tapUUID: UUID = {
        let b = Array(SHA256.hash(data: Data((uid + ".tap").utf8)).prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }()

    // The kernel drops the lease on renderer exit, including a crash. Never delete
    // the lock file: replacing its inode would allow two owners at the same time.
    static func acquireLease() -> Int32? {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(uid + ".lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }

    static func object(_ selector: AudioObjectPropertySelector, uid: String) -> AudioObjectID {
        var key = uid as CFString
        return withUnsafePointer(to: &key) { pointer in
            number(AudioObjectID(kAudioObjectSystemObject), selector, qualifier: pointer, size: UInt32(MemoryLayout<CFString>.size))
        }
    }

    static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       qualifier: UnsafeRawPointer? = nil, size: UInt32 = 0) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var length = UInt32(MemoryLayout.size(ofValue: value))
        return AudioObjectGetPropertyData(object, &address, size, qualifier, &length, &value) == noErr ? value : 0
    }

    static func hasInputChannels(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &bytes) == noErr,
              bytes >= MemoryLayout<AudioBufferList>.size else { return false }
        let data = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { data.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &bytes, data) == noErr else { return false }
        return UnsafeMutableAudioBufferListPointer(data.assumingMemoryBound(to: AudioBufferList.self)).contains { $0.mNumberChannels > 0 }
    }

    @available(macOS 14.2, *)
    static func removeStaleObjects() {
        let aggregate = object(kAudioHardwarePropertyTranslateUIDToDevice, uid: uid)
        let tap = object(kAudioHardwarePropertyTranslateUIDToTap, uid: tapUUID.uuidString)
        let aggregateRemoved = aggregate == kAudioObjectUnknown || AudioHardwareDestroyAggregateDevice(aggregate) == noErr
        let tapRemoved = tap == kAudioObjectUnknown || AudioHardwareDestroyProcessTap(tap) == noErr
        if aggregateRemoved && tapRemoved { UserDefaults.standard.removeObject(forKey: cleanupKey) }
    }
}

enum ScreenMicrophoneRenderer {
    static let argument = "--jika-screen-microphone-renderer"

    static func run() -> Int32 {
        // If the parent quits during setup, let the usual teardown release HAL
        // objects instead of dying to SIGPIPE while writing the readiness reply.
        _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
        var begin: UInt8 = 0
        guard #available(macOS 14.2, *), read(STDIN_FILENO, &begin, 1) == 1, begin == 1 else { return EXIT_FAILURE }
        let deadline = ContinuousClock.now + .seconds(1)
        var lock = ScreenMicrophoneHAL.acquireLease()
        while lock == nil, ContinuousClock.now < deadline {
            usleep(20_000)
            lock = ScreenMicrophoneHAL.acquireLease()
        }
        guard let lease = lock else {
            _ = sendReply(.busy)
            return EXIT_FAILURE
        }
        defer { close(lease) }
        guard parentIsConnected else { return EXIT_FAILURE }
        var ready = false
        do {
            try render(ready: &ready)
            return EXIT_SUCCESS
        } catch {
            if !ready { _ = sendReply(error as? ScreenMicrophoneError ?? .unavailable) }
            return EXIT_FAILURE
        }
    }

    private static func sendReply(_ error: ScreenMicrophoneError?) -> Bool {
        var code = error?.rawValue ?? 0
        return write(STDOUT_FILENO, &code, MemoryLayout<UInt32>.size) == MemoryLayout<UInt32>.size
    }

    private static var parentIsConnected: Bool {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        return poll(&descriptor, 1, 0) >= 0 && descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0
    }

    @available(macOS 14.2, *)
    private static func render(ready: inout Bool) throws {
        ScreenMicrophoneHAL.removeStaleObjects()
        UserDefaults.standard.set(true, forKey: ScreenMicrophoneHAL.cleanupKey)
        UserDefaults.standard.synchronize()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let format = ScreenMicrophonePCM.format
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        // Register this PID with HAL using silence. No PCM is read until the
        // always-muted tap and the input-only public device both exist.
        do { try engine.start() } catch { throw ScreenMicrophoneError.output }
        defer { engine.stop() }
        var pid = getpid()
        let process = withUnsafePointer(to: &pid) {
            ScreenMicrophoneHAL.number(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject,
                                       qualifier: $0, size: UInt32(MemoryLayout<pid_t>.size))
        }
        guard process != kAudioObjectUnknown else { throw ScreenMicrophoneError.process }
        // This private tap never feeds a consumer. It keeps the process muted even
        // if another client deletes or reconfigures the publicly visible tap while
        // already scheduled PCM is still rendering.
        let guardDescription = tapDescription(for: process, privateGuard: true)
        var privateTap: AudioObjectID = 0
        try ScreenMicrophoneError.check(AudioHardwareCreateProcessTap(guardDescription, &privateTap), at: .muteTap)
        defer { AudioHardwareDestroyProcessTap(privateTap) }
        // HAL only applies a tap's mute once an aggregate references it.
        var muteDevice: AudioDeviceID = 0
        let muteComposition = aggregateDescription(for: guardDescription.uuid, privateGuard: true)
        try ScreenMicrophoneError.check(AudioHardwareCreateAggregateDevice(muteComposition as CFDictionary, &muteDevice), at: .muteTap)
        defer { AudioHardwareDestroyAggregateDevice(muteDevice) }
        let description = tapDescription(for: process)
        var tap: AudioObjectID = 0
        try ScreenMicrophoneError.check(AudioHardwareCreateProcessTap(description, &tap), at: .tap)
        var device: AudioDeviceID = 0
        defer {
            // Keep the tap muted until render I/O has actually stopped.
            player.stop()
            engine.stop()
            if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
            AudioHardwareDestroyProcessTap(tap)
            ScreenMicrophoneHAL.removeStaleObjects()
        }
        let composition = aggregateDescription(for: description.uuid)
        guard parentIsConnected else { throw ScreenMicrophoneError.unavailable }
        try ScreenMicrophoneError.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), at: .aggregate)
        let deadline = ContinuousClock.now + .seconds(1)
        while ScreenMicrophoneHAL.object(kAudioHardwarePropertyTranslateUIDToDevice, uid: ScreenMicrophoneHAL.uid) != device ||
                !ScreenMicrophoneHAL.hasInputChannels(device) {
            guard parentIsConnected, ContinuousClock.now < deadline else { throw ScreenMicrophoneError.input }
            usleep(10_000)
        }
        let output = ScreenMicrophoneHAL.number(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        guard output != kAudioObjectUnknown, sendReply(nil) else {
            throw ScreenMicrophoneError.unavailable
        }
        ready = true
        // Playout follows the virtual input's actual render completions, not
        // packet arrivals. Stop it before either of the mute taps is released.
        let scheduler = try ScreenAudioScheduler(player: player, microphone: true)
        defer { scheduler.stop() }
        let packetBytes = ScreenMicrophonePipe.size
        var packet = [UInt8](repeating: 0, count: packetBytes)
        var filled = 0
        var pollFD = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while true {
            guard engine.isRunning,
                  ScreenMicrophoneHAL.number(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) == output,
                  ScreenMicrophoneHAL.object(kAudioHardwarePropertyTranslateUIDToTap, uid: description.uuid.uuidString) == tap,
                  ScreenMicrophoneHAL.object(kAudioHardwarePropertyTranslateUIDToDevice, uid: ScreenMicrophoneHAL.uid) == device else {
                throw ScreenMicrophoneError.unavailable
            }
            let ready = poll(&pollFD, 1, 200)
            if ready == 0 || (ready == -1 && errno == EINTR) { continue }
            // On shutdown discard even bytes already waiting in the pipe.
            guard ready == 1, pollFD.revents & Int16(POLLHUP | POLLERR) == 0 else { break }
            let count = packet.withUnsafeMutableBytes {
                read(STDIN_FILENO, $0.baseAddress!.advanced(by: filled), packetBytes - filled)
            }
            guard count > 0 else { break }
            filled += count
            guard filled == packetBytes else { continue }
            filled = 0
            guard let frame = ScreenMicrophonePipe.decode(Data(packet)) else { continue }
            scheduler.enqueue(frame)
        }
    }

    @available(macOS 14.2, *)
    static func tapDescription(for process: AudioObjectID, privateGuard: Bool = false) -> CATapDescription {
        let description = CATapDescription(monoMixdownOfProcesses: [process])
        description.name = privateGuard ? "JIKA Microphone renderer" : "JIKA Microphone"
        description.uuid = privateGuard ? UUID() : ScreenMicrophoneHAL.tapUUID
        description.isPrivate = privateGuard
        description.muteBehavior = .muted
        return description
    }

    static func aggregateDescription(for tap: UUID, privateGuard: Bool = false) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: privateGuard ? "JIKA Microphone renderer" : "JIKA Microphone",
            kAudioAggregateDeviceUIDKey: privateGuard ? ScreenMicrophoneHAL.uid + ".mute" : ScreenMicrophoneHAL.uid,
            kAudioAggregateDeviceIsPrivateKey: privateGuard ? 1 : 0,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uuidString]]
        ]
    }
}
