import AVFoundation
import UIKit

@MainActor
final class ScreenMicrophoneRouteRecovery {
    private var pending: Task<Void, Never>?
    private var recentRecoveries: [ContinuousClock.Instant] = []

    static func startWhenRouteIsReady(_ start: () throws -> Void) async throws {
        for delay in [80, 160, 0] {
            try Task.checkCancellation()
            do { try start(); return } catch {
                let errorCode = error as NSError
                let startupErrors = [kAudioUnitErr_FormatNotSupported, kAudioUnitErr_FailedInitialization,
                                     kAudioUnitErr_Uninitialized, kAudioUnitErr_CannotDoInCurrentContext]
                let transient = error as? ScreenMicrophoneCapture.Failure == .unavailable ||
                    (errorCode.domain == NSOSStatusErrorDomain && startupErrors.contains(OSStatus(clamping: errorCode.code)))
                guard transient else { throw error }
                guard delay > 0 else { throw ScreenMicrophoneCapture.Failure.configurationFailed }
                GuestDiagnostics.record("viewer.microphone.configuration.retry code=\(errorCode.code)")
                try await Task.sleep(for: .milliseconds(delay))
            }
        }
    }

    func schedule(restore: @escaping () throws -> Void, failed: @escaping () -> Void) {
        guard pending == nil else { return }
        let now = ContinuousClock.now
        recentRecoveries.removeAll { now - $0 > .seconds(3) }
        guard recentRecoveries.count < 3 else { failed(); return }
        recentRecoveries.append(now)
        pending = Task { [weak self] in
            // Input/output formats can settle at different times during a route change.
            // Yield the notification callback before touching AVAudioEngine again.
            do {
                try await Task.sleep(for: .milliseconds(80))
                try await Self.startWhenRouteIsReady(restore)
            } catch {
                guard !Task.isCancelled else { return }
                self?.pending = nil
                failed()
                return
            }
            self?.pending = nil
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        recentRecoveries.removeAll()
    }
}

@MainActor
final class ScreenMicrophoneCapture {
    enum Failure: Error { case permissionDenied, busy, interrupted, configurationFailed, unavailable }

    private static weak var owner: ScreenMicrophoneCapture?
    private static var dictationOwners = Set<UUID>()
    static var playbackEngine: AVAudioEngine? { owner?.engine }

    static func beginDictation(_ id: UUID) {
        dictationOwners.insert(id)
        owner?.fail(.busy)
    }

    static func endDictation(_ id: UUID) { dictationOwners.remove(id) }

    private let requestPermission: () async -> Bool
    private var id: UUID?
    private var engine: AVAudioEngine?
    private var tap: ScreenMicrophoneTap?
    private var lastSequence: UInt32 = 0
    private var startingEngine = false
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var sending: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private let routeRecovery = ScreenMicrophoneRouteRecovery()
    private var onFailure: (@MainActor (Error) -> Void)?

    init(requestPermission: @escaping () async -> Bool = { await AVAudioApplication.requestRecordPermission() }) {
        self.requestPermission = requestPermission
    }

    func start(onPacket: @escaping @MainActor (ScreenAudioPacket) async throws -> Void,
               onFailure: @escaping @MainActor (Error) -> Void) async throws {
        stop()
        guard Self.owner == nil, Self.dictationOwners.isEmpty else { throw Failure.busy }
        let id = UUID()
        self.id = id
        lastSequence = 0
        self.onFailure = onFailure
        Self.owner = self
        do {
            // The viewer calls this only after an explicit request and host acceptance.
            let granted = await requestPermission()
            guard self.id == id, !Task.isCancelled else { throw CancellationError() }
            guard granted else { throw Failure.permissionDenied }
            guard UIApplication.shared.applicationState != .background else { throw Failure.interrupted }
            try await startEngine(id: id, onPacket: onPacket)
        } catch {
            if self.id == id { stop() }
            throw error
        }
    }

    private func startEngine(id: UUID, onPacket: @escaping @MainActor (ScreenAudioPacket) async throws -> Void) async throws {
        let session = AVAudioSession.sharedInstance()
        previous = (session.category, session.mode, session.categoryOptions)
        ScreenAudioPlaybackSession.resetPlaybackEngines()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)

        let engine = AVAudioEngine()
        self.engine = engine
        ScreenAudioPlaybackSession.prepareDuplexPlayback(on: engine)
        observeInterruptions(engine, id: id, onPacket: onPacket)
        startingEngine = true
        defer { if self.id == id { startingEngine = false } }
        try await ScreenMicrophoneRouteRecovery.startWhenRouteIsReady {
            guard self.id == id else { throw CancellationError() }
            guard UIApplication.shared.applicationState != .background else { throw Failure.interrupted }
            do {
                let input = engine.inputNode
                if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
                try self.startIO(engine, id: id, onPacket: onPacket)
            } catch {
                self.stopIO(engine)
                throw error
            }
        }
        GuestDiagnostics.record("viewer.microphone.io.started")
    }

    private func startIO(_ engine: AVAudioEngine, id: UUID,
                         onPacket: @escaping @MainActor (ScreenAudioPacket) async throws -> Void) throws {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else { throw Failure.unavailable }
        let tap = ScreenMicrophoneTap()
        self.tap = tap
        Self.installTap(input, bufferSize: AVAudioFrameCount(hardware.sampleRate / 50), tap: tap)
        engine.prepare()
        try engine.start()
        sending = Task.detached(priority: .userInitiated) { [weak self, lastSequence] in
            do {
                try await tap.deliver(after: lastSequence) { packet, capturedAt in
                    guard let self else { throw CancellationError() }
                    try await self.send(packet, capturedAt: capturedAt, id: id, onPacket: onPacket)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.fail(error, id: id)
            }
        }
    }

    private nonisolated static func installTap(_ input: AVAudioInputNode, bufferSize: AVAudioFrameCount,
                                               tap: ScreenMicrophoneTap) {
        // Leave the bus in its negotiated format when hardware routes are changing.
        input.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, time in
            tap.yield(buffer, at: time)
        }
    }

    private func send(_ packet: ScreenAudioPacket, capturedAt: ContinuousClock.Instant, id: UUID,
                      onPacket: @MainActor (ScreenAudioPacket) async throws -> Void) async throws {
        guard self.id == id, !Task.isCancelled else { throw CancellationError() }
        // A route restart replaces the tap, but not the active media channel.
        lastSequence = packet.sequence
        guard ContinuousClock.now - capturedAt <= ScreenMicrophoneTap.maxAge else { return }
        try await onPacket(packet)
    }

    private func observeInterruptions(_ engine: AVAudioEngine, id: UUID,
                                      onPacket: @escaping @MainActor (ScreenAudioPacket) async throws -> Void) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
                guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      type == AVAudioSession.InterruptionType.began.rawValue else { return }
                let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                MainActor.assumeIsolated {
                    GuestDiagnostics.record("viewer.microphone.interruption.began reason=\(reason.map(String.init) ?? "unknown")")
                    self?.fail(Failure.interrupted, id: id)
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fail(Failure.interrupted, id: id) }
            },
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self, let engine, self.id == id, self.engine === engine,
                          !self.startingEngine, !engine.isRunning else { return }
                    GuestDiagnostics.record("viewer.microphone.configuration.changed")
                    self.routeRecovery.schedule(restore: { [weak self, weak engine] in
                        guard let self, let engine, self.id == id, self.engine === engine else { return }
                        guard UIApplication.shared.applicationState != .background else {
                            self.fail(Failure.interrupted, id: id)
                            return
                        }
                        guard !engine.isRunning else { return }
                        ScreenAudioPlaybackSession.resetPlaybackEngines()
                        self.stopIO(engine)
                        try self.startIO(engine, id: id, onPacket: onPacket)
                        GuestDiagnostics.record("viewer.microphone.configuration.restored")
                    }, failed: { [weak self] in
                        GuestDiagnostics.record("viewer.microphone.configuration.failed")
                        self?.fail(Failure.configurationFailed, id: id)
                    })
                }
            }
        ]
    }

    private func fail(_ error: Failure) {
        guard let id else { return }
        fail(error, id: id)
    }

    private func fail(_ error: Error, id: UUID) {
        guard self.id == id, !Task.isCancelled else { return }
        let report = onFailure
        stop()
        report?(error)
    }

    func stop() {
        guard id != nil else { return }
        id = nil
        startingEngine = false
        onFailure = nil
        let ownsSession = Self.owner == nil || Self.owner === self
        if ownsSession { Self.owner = nil }
        routeRecovery.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let engine {
            ScreenAudioPlaybackSession.endDuplexPlayback(on: engine)
            stopIO(engine)
            self.engine = nil
        }
        if ownsSession, let (category, mode, options) = previous {
            previous = nil
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(category, mode: mode, options: options)
            ScreenAudioPlaybackSession.recordingDidRestoreSession()
        }
    }

    private func stopIO(_ engine: AVAudioEngine) {
        sending?.cancel()
        sending = nil
        tap?.finish()
        engine.stop()
        if tap != nil { engine.inputNode.removeTap(onBus: 0) }
        tap = nil
    }

    isolated deinit { stop() }
}
