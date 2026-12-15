import Foundation

@MainActor
protocol ScreenMicrophoneOutput: AnyObject {
    var onFailure: (() -> Void)? { get set }
    func start() async throws
    func enqueue(_ packet: ScreenAudioPacket)
    func stop()
}

/// One screen at a time can supply the Mac input. A subscription alone never creates a device.
@MainActor
final class ScreenMicrophoneHost {
    private static weak var owner: ScreenMicrophoneHost?
    private let device: ScreenMicrophoneOutput
    private let onFailure: (String) -> Void
    private let onReady: () -> Void
    private var startup: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var deadline = ContinuousClock.now
    private var ready = false
    private var receiving = false
    private var preroll: [(packet: ScreenAudioPacket, arrival: ContinuousClock.Instant)] = []

    private init(device: ScreenMicrophoneOutput, onReady: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
        self.device = device
        self.onReady = onReady
        self.onFailure = onFailure
    }

    static func reserve(onReady: @escaping () -> Void, onFailure: @escaping (String) -> Void,
                        device: ScreenMicrophoneOutput? = nil) -> ScreenMicrophoneHost? {
        guard #available(macOS 14.2, *), owner == nil else { return nil }
        let host = ScreenMicrophoneHost(device: device ?? ScreenMicrophoneDevice(), onReady: onReady, onFailure: onFailure)
        owner = host
        host.armWatchdog(timeout: .seconds(90))
        return host
    }

    private func armWatchdog(timeout: Duration) {
        // Allow time for the phone's first permission prompt. Once PCM starts flowing,
        // silence is a normal packet too, so a dead media channel can be timed out.
        watchdog?.cancel()
        deadline = .now + timeout
        watchdog = Task { [weak self] in
            while let deadline = self?.deadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, Self.owner === self else { return }
                if self.deadline <= .now { self.onFailure("timeout"); return }
            }
        }
    }

    func receive(_ packet: ScreenAudioPacket) {
        guard Self.owner === self, packet.data.count == ScreenMicrophonePCM.packetBytes else { return }
        if ready {
            deadline = .now + .seconds(5)
            if !receiving {
                receiving = true
                onReady()
            }
            device.enqueue(packet)
            return
        }
        // Retain at most one fresh startup window while HAL publishes the input.
        // Continued arrivals must not postpone a hung startup indefinitely.
        if preroll.count > ScreenAudioTiming.minimum { preroll.removeFirst() }
        preroll.append((packet, .now))
        guard startup == nil else { return }
        armWatchdog(timeout: .seconds(5))
        device.onFailure = { [weak self] in self?.onFailure("device") }
        startup = Task { [weak self] in
            guard let self, Self.owner === self, !Task.isCancelled else { return }
            do {
                try await self.device.start()
                guard Self.owner === self, !Task.isCancelled else { return }
                GuestDiagnostics.record("host.microphone.device.ready")
                self.ready = true
                let window = self.preroll
                self.preroll.removeAll()
                let cutoff = ContinuousClock.now - .milliseconds(ScreenAudioTiming.minimum * 20)
                for entry in window where entry.arrival >= cutoff {
                    self.receive(entry.packet)
                }
            } catch {
                if Self.owner === self, !Task.isCancelled {
                    GuestDiagnostics.record("host.microphone.start.failed code=\((error as NSError).code)")
                    self.onFailure((error as? ScreenMicrophoneError)?.reason ?? "device")
                }
            }
        }
    }

    func stop() {
        guard Self.owner === self else { return }
        Self.owner = nil
        watchdog?.cancel()
        watchdog = nil
        preroll.removeAll()
        guard let task = startup else { return }
        task.cancel()
        startup = nil
        device.onFailure = nil
        device.stop()
        ready = false
        receiving = false
    }

    static func terminate() { owner?.stop() }
}
