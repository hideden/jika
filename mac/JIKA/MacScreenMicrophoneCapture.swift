import AppKit
@preconcurrency import AVFoundation
import CoreAudio

/// The viewer opens exactly one input. No capture graph, device enumeration
/// or permission request is needed while listening to the other Mac.
@MainActor
protocol MacScreenMicrophoneInput: AnyObject {
    func authorize() async -> Bool
    func start(_ tap: ScreenMicrophoneTap) async throws
    func validate() throws
    func stop()
}

@MainActor
final class ScreenMicrophoneCapture {
    enum Failure: Error { case permissionDenied, busy, unsafeInput, routeChanged, unavailable }
    private static weak var owner: ScreenMicrophoneCapture?
    private let input: MacScreenMicrophoneInput
    private var tap: ScreenMicrophoneTap?
    private var sending: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var lastPacket = ContinuousClock.now
    private var sleepObserver: NSObjectProtocol?
    private var failure: ((Error) -> Void)?

    init(input: MacScreenMicrophoneInput? = nil) {
        self.input = input ?? MacMicrophoneInput()
    }

    func start(onPacket: @escaping @MainActor (ScreenAudioPacket) async throws -> Void,
               onFailure: @escaping @MainActor (Error) -> Void) async throws {
        guard Self.owner == nil else { throw Failure.busy }
        Self.owner = self
        let tap = ScreenMicrophoneTap()
        self.tap = tap
        failure = onFailure
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self, weak tap] _ in
            Task { @MainActor in
                guard let self, let tap, self.tap === tap else { return }
                self.fail(Failure.routeChanged)
            }
        }
        do {
            let permitted = await input.authorize()
            try Task.checkCancellation()
            guard self.tap === tap else { throw CancellationError() }
            guard permitted else { throw Failure.permissionDenied }
            try await input.start(tap)
            try Task.checkCancellation()
            guard self.tap === tap else { throw CancellationError() }
            try input.validate()
            // A silent microphone still produces PCM. An unsupported format
            // or stalled device can leave the session running with no packets.
            lastPacket = .now
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    guard let self, self.tap === tap else { return }
                    do { try self.input.validate() } catch { self.fail(error); return }
                    if ContinuousClock.now - self.lastPacket >= .seconds(5) {
                        self.fail(Failure.unavailable)
                        return
                    }
                }
            }
            sending = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try await tap.deliver(after: 0) { packet, capturedAt in
                        guard let self else { throw CancellationError() }
                        try await self.send(packet, capturedAt: capturedAt, tap: tap, onPacket: onPacket)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.fail(error, for: tap)
                }
            }
        } catch {
            if self.tap === tap { stop() }
            throw error
        }
    }

    private func send(_ packet: ScreenAudioPacket, capturedAt: ContinuousClock.Instant, tap: ScreenMicrophoneTap,
                      onPacket: @MainActor (ScreenAudioPacket) async throws -> Void) async throws {
        guard self.tap === tap, !Task.isCancelled else { throw CancellationError() }
        try input.validate()
        guard ContinuousClock.now - capturedAt <= ScreenMicrophoneTap.maxAge else { return }
        lastPacket = .now
        try await onPacket(packet)
    }

    private func fail(_ error: Error, for expected: ScreenMicrophoneTap? = nil) {
        guard let tap, expected == nil || expected === tap else { return }
        let callback = failure
        stop()
        callback?(error)
    }

    func stop() {
        guard let tap else { return }
        self.tap = nil
        failure = nil
        if Self.owner === self { Self.owner = nil }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        sleepObserver = nil
        monitor?.cancel()
        monitor = nil
        sending?.cancel()
        sending = nil
        tap.finish()
        input.stop()
    }

    isolated deinit { stop() }
}

/// Pin the current input instead of following the default to a different
/// microphone mid-call. There is no monitoring output or device-setting write.
@MainActor
private final class MacMicrophoneInput: MacScreenMicrophoneInput {
    private let queue = DispatchQueue(label: "dev.hideden.jika.microphone.input", qos: .userInitiated)
    private var device: AVCaptureDevice?
    private var session: AVCaptureSession?
    private var sink: MacMicrophoneSamples?

    func authorize() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start(_ tap: ScreenMicrophoneTap) async throws {
        guard let device = AVCaptureDevice.default(for: .audio), device.isConnected else {
            throw ScreenMicrophoneCapture.Failure.unavailable
        }
        guard MacMicrophoneSamples.safeInput(uid: device.uniqueID, name: device.localizedName,
                                            transport: UInt32(bitPattern: device.transportType)) else {
            throw ScreenMicrophoneCapture.Failure.unsafeInput
        }
        self.device = device
        let session = AVCaptureSession()
        self.session = session
        let sink = MacMicrophoneSamples(tap: tap)
        self.sink = sink
        // Blocking capture setup and teardown run in order on the same queue.
        let queue = self.queue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    let output = AVCaptureAudioDataOutput()
                    guard session.canAddInput(input) else { throw ScreenMicrophoneCapture.Failure.unavailable }
                    session.addInput(input)
                    guard session.canAddOutput(output) else { throw ScreenMicrophoneCapture.Failure.unavailable }
                    output.setSampleBufferDelegate(sink, queue: queue)
                    session.addOutput(output)
                    session.startRunning()
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func validate() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw ScreenMicrophoneCapture.Failure.permissionDenied
        }
        guard let device, device.isConnected, session?.isRunning == true,
              AVCaptureDevice.default(for: .audio)?.uniqueID == device.uniqueID else {
            throw ScreenMicrophoneCapture.Failure.routeChanged
        }
    }

    func stop() {
        if let session { queue.async { session.stopRunning() } }
        session = nil
        device = nil
        sink = nil
    }
}

final class MacMicrophoneSamples: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
    private let tap: ScreenMicrophoneTap
    init(tap: ScreenMicrophoneTap) { self.tap = tap }

    static func safeInput(uid: String, name: String, transport: UInt32) -> Bool {
        // Both release and development helpers use a per-user UID. Aggregates
        // can wrap that same input under a different UID and a custom name.
        !uid.isEmpty && !uid.contains(".screen-microphone.") &&
            !name.hasPrefix("JIKA Microphone") && transport != kAudioDeviceTransportTypeAggregate
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        append(sampleBuffer)
    }

    func append(_ sample: CMSampleBuffer) {
        guard sample.isValid, sample.dataReadiness == .ready, let description = sample.formatDescription,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              stream.pointee.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: stream), format.sampleRate > 0,
              sample.numSamples > 0, sample.numSamples <= Int(format.sampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else { return }
        buffer.frameLength = buffer.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(buffer.frameLength),
                                                          into: buffer.mutableAudioBufferList) == noErr else { return }
        let timestamp = sample.presentationTimeStamp
        let time = timestamp.isNumeric
            ? AVAudioTime(sampleTime: timestamp.convertScale(Int32(format.sampleRate), method: .default).value,
                          atRate: format.sampleRate) : nil
        // Capture presentation times use a host clock. Rounding them to the
        // device's sample clock must not reset every partial 20 ms packet.
        tap.yield(buffer, at: time, tolerance: AVAudioFramePosition(format.sampleRate / 1_000))
    }
}
