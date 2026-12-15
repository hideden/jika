#if os(macOS)
import CoreGraphics
import Foundation

/// Runs only while the viewer has subscribed and the host is sharing a visible display.
@MainActor
final class ScreenAudioSender {
    private let transport: Transport
    private let screenID: UUID?
    private var displayID: CGDirectDisplayID?
    private var capture: ScreenSystemAudioCapture?
    private var startup: Task<Void, Never>?

    init(transport: Transport, screenID: UUID?) {
        self.transport = transport
        self.screenID = screenID
    }

    func setDisplay(_ nextDisplay: CGDirectDisplayID?) {
        guard displayID != nextDisplay else { return }
        displayID = nextDisplay
        startup?.cancel()
        startup = nil
        capture?.stop()
        capture = nil
        guard let nextDisplay else { return }

        let source = ScreenSystemAudioCapture()
        capture = source
        startup = Task { [weak self, source, transport, screenID] in
            do {
                try Task.checkCancellation()
                var previous: UInt32 = 0
                try await source.start(displayID: nextDisplay, onPacket: { packet in
                    // The channel can outlive this capture (e.g. when changing displays).
                    let advance = packet.sequence &- previous
                    previous = packet.sequence
                    try await transport.sendScreenAudioPacket(packet.data, advance: advance, screenID: screenID)
                }, onFailure: { [weak self, weak source] error in
                    guard let source else { return }
                    self?.failed(source, error: error)
                })
            } catch {
                self?.failed(source, error: error)
            }
        }
    }

    private func failed(_ source: ScreenSystemAudioCapture, error: Error) {
        guard capture === source else { return }
        GuestDiagnostics.record("host.screen.audio.failed code=\((error as NSError).code)")
        setDisplay(nil)
        Task { [weak self] in
            guard let self, self.capture == nil, self.transport.screenAudioRequested else { return }
            await self.transport.reportScreenAudioUnavailable(screenID: self.screenID)
        }
    }
}
#endif
