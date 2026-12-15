import Combine
import Foundation
#if os(iOS)
import AVFAudio
#endif

@MainActor
final class ScreenMicrophoneSession: ObservableObject {
    enum State { case off, requesting, active }
    @Published private(set) var state = State.off
    @Published private(set) var message: String?
    private weak var transport: Transport?
    private var screenID: UUID?
    private var authorized: () -> Bool = { false }
    private var operation: Task<Void, Never>?
    private var isHost = false
    private var source: ScreenMicrophoneCapture?
    #if os(macOS)
    private let input: MacScreenMicrophoneInput?
    private let output: ScreenMicrophoneOutput?

    init(input: MacScreenMicrophoneInput? = nil, output: ScreenMicrophoneOutput? = nil) {
        self.input = input
        self.output = output
    }

    private var host: ScreenMicrophoneHost?
    private var preferenceChanges: AnyCancellable?
    private var defaults = UserDefaults.standard
    #endif

    func bind(_ transport: Transport, screenID: UUID?, isHost: Bool, defaults: UserDefaults,
              authorized: @escaping () -> Bool) {
        if self.transport != nil { unbind() }
        self.isHost = isHost
        self.transport = transport
        self.screenID = screenID
        self.authorized = authorized
        if isHost {
            #if os(macOS)
            bindHost(transport, defaults: defaults)
            #endif
            return
        }
        transport.onScreenMicrophoneAccepted = { [weak self] in self?.startSending() }
        transport.onScreenMicrophoneUnavailable = { [weak self] in
            guard let self, self.state != .off else { return }
            let reason = self.transport?.screenMicrophoneFailureReason
            let accepted = self.source != nil
            GuestDiagnostics.record("viewer.microphone.peer-unavailable accepted=\(accepted) reason=\(reason ?? "unknown")")
            self.stop()
            self.message = Self.hostMessage(for: reason, accepted: accepted)
        }
    }

    #if os(macOS)
    private func bindHost(_ transport: Transport, defaults: UserDefaults) {
        self.defaults = defaults
        transport.onScreenMicrophoneRequest = { [weak self] requested in
            if requested { self?.acceptRequest() } else if self?.state != .off { self?.clear() }
        }
        transport.onScreenMicrophonePacket = { [weak self] frame in
            guard let self, let host = self.host else { return }
            guard self.authorized() else { self.stopReceiving(reason: "screen"); return }
            guard self.permitted else { self.stopReceiving(reason: "disabled"); return }
            host.receive(frame)
        }
        preferenceChanges = NotificationCenter.default.publisher(for: MacScreenSharingPreferences.microphoneDidChange)
            .sink { [weak self] _ in
                guard let self else { return }
                self.message = nil
                if !self.permitted { self.stopReceiving(reason: "disabled") }
            }
    }
    #endif

    static func hostMessage(for reason: String?, accepted: Bool) -> String {
        switch reason {
        case "disabled": return L("screen.microphone.host.disabled")
        case "screen": return L("screen.microphone.host.screen")
        case "unsupported": return L("screen.microphone.os.required")
        case "busy": return L("screen.microphone.host.busy")
        case "device": return L("screen.microphone.host.failed")
        case "permission": return L("screen.microphone.host.permission")
        case "timeout": return L("screen.microphone.host.timeout")
        case "stopped": return L("screen.microphone.host.stopped")
        default:
            // Older hosts close the channel without a reason, even after acceptance.
            return accepted ? L("screen.microphone.connection.lost") : L("screen.microphone.unavailable")
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard !isHost else { return }
        message = nil
        if !enabled { stop(); return }
        guard state == .off, authorized(), let transport else { return }
        state = .requesting
        operation?.cancel()
        operation = Task { [weak self, screenID] in
            guard !Task.isCancelled, let self else { return }
            guard self.authorized() else { self.stop(); return }
            do { try await transport.requestScreenMicrophone(true, screenID: screenID) }
            catch {
                guard !Task.isCancelled else { return }
                GuestDiagnostics.record("viewer.microphone.request.failed code=\((error as NSError).code)")
                self.stop()
                self.message = L("screen.microphone.request.failed")
            }
        }
    }

    private func startSending() {
        guard !isHost, state == .requesting, let transport, source == nil else { return }
        guard authorized() else { stop(); return }
        GuestDiagnostics.record("viewer.microphone.accepted")
        #if os(macOS)
        let capture = ScreenMicrophoneCapture(input: input)
        #else
        let capture = ScreenMicrophoneCapture()
        #endif
        source = capture
        operation = Task { [weak self, weak capture, screenID] in
            do {
                guard let capture, !Task.isCancelled else { return }
                try await capture.start(onPacket: { [weak self, weak capture] packet in
                    guard let self, let capture, self.source === capture, self.state == .active else { return }
                    guard self.authorized() else { self.stop(); return }
                    try await transport.sendScreenMicrophonePacket(packet.data, sequence: packet.sequence, screenID: screenID)
                }, onFailure: { [weak self, weak capture] error in
                    guard let self, let capture, self.source === capture else { return }
                    self.captureFailed(error)
                })
                if let self, self.source === capture, !Task.isCancelled {
                    guard self.authorized() else { self.stop(); return }
                    self.state = .active
                    GuestDiagnostics.record("viewer.microphone.active")
                }
            } catch {
                if let capture, self?.source === capture, !Task.isCancelled { self?.captureFailed(error) }
            }
        }
    }

    private func captureFailed(_ error: Error) {
        let issue = Self.captureIssue(for: error)
        GuestDiagnostics.record("viewer.microphone.failed state=\(state) reason=\(issue.reason) code=\((error as NSError).code)")
        stop()
        message = issue.message
    }

    static func captureIssue(for error: Error) -> (reason: String, message: String) {
        #if os(iOS)
        let systemError = error as NSError
        if systemError.domain == NSOSStatusErrorDomain {
            switch AVAudioSession.ErrorCode(rawValue: systemError.code) {
            case .insufficientPriority, .cannotInterruptOthers, .siriIsRecording:
                return ("priority", L("screen.microphone.priority"))
            default: break
            }
        }
        return switch error as? ScreenMicrophoneCapture.Failure {
        case .permissionDenied: ("permission", L("screen.microphone.denied"))
        case .busy: ("busy", L("screen.microphone.busy"))
        case .interrupted: ("interrupted", L("screen.microphone.interrupted"))
        case .configurationFailed: ("configuration", L("screen.microphone.configuration.failed"))
        case .unavailable: ("unavailable", L("screen.microphone.capture.failed"))
        case nil: ("other", L("screen.microphone.capture.failed"))
        }
        #else
        return switch error as? ScreenMicrophoneCapture.Failure {
        case .permissionDenied: ("permission", L("screen.microphone.mac.denied"))
        case .busy: ("busy", L("screen.microphone.mac.busy"))
        case .unsafeInput: ("input", L("screen.microphone.mac.input"))
        case .routeChanged: ("route", L("screen.microphone.mac.changed"))
        case .unavailable, nil: ("unavailable", L("screen.microphone.capture.failed"))
        }
        #endif
    }

    #if os(macOS)
    private var permitted: Bool { defaults.bool(forKey: MacScreenSharingPreferences.receiveMicrophoneKey) }

    private func acceptRequest() {
        clear()
        let rejection = reserveHost()
        if let rejection {
            message = Self.hostMessage(for: rejection, accepted: false)
        } else {
            state = .requesting
        }
        reply(reason: rejection)
    }

    private func reserveHost() -> String? {
        guard authorized() else { return "screen" }
        guard #available(macOS 14.2, *) else { return "unsupported" }
        guard permitted else { return "disabled" }
        host = ScreenMicrophoneHost.reserve(onReady: { [weak self] in
            self?.state = .active
        }, onFailure: { [weak self] reason in
            self?.stopReceiving(reason: reason)
            self?.message = Self.hostMessage(for: reason, accepted: true)
        }, device: output)
        return host == nil ? "busy" : nil
    }

    private func stopReceiving(reason: String) {
        guard state != .off else { return }
        clear()
        reply(reason: reason)
    }

    private func reply(reason: String?) {
        guard let transport else { return }
        let revision = transport.screenMicrophoneRequestRevision
        GuestDiagnostics.record("host.microphone.reply revision=\(revision) reason=\(reason ?? "accepted")")
        operation = Task { [weak self, screenID] in
            guard !Task.isCancelled else { return }
            do {
                try await transport.acceptScreenMicrophone(reason == nil, screenID: screenID,
                                                           revision: revision, reason: reason)
            } catch {
                guard !Task.isCancelled, reason == nil else { return }
                self?.clear()
                self?.message = L("screen.microphone.connection.lost")
            }
        }
    }
    #endif

    func stop() {
        #if os(macOS)
        if isHost { stopReceiving(reason: authorized() ? "stopped" : "screen"); return }
        #endif
        guard state != .off else { return }
        clear()
        guard let transport else { return }
        operation = Task { [screenID] in
            guard !Task.isCancelled else { return }
            try? await transport.requestScreenMicrophone(false, screenID: screenID)
        }
    }

    private func clear() {
        operation?.cancel()
        operation = nil
        source?.stop()
        source = nil
        #if os(macOS)
        host?.stop()
        host = nil
        #endif
        state = .off
        message = nil
    }

    func unbind() {
        clear()
        transport?.onScreenMicrophoneRequest = nil
        transport?.onScreenMicrophonePacket = nil
        transport?.onScreenMicrophoneAccepted = nil
        transport?.onScreenMicrophoneUnavailable = nil
        #if os(macOS)
        preferenceChanges = nil
        #endif
        transport = nil
        authorized = { false }
    }

    isolated deinit {
        operation?.cancel()
        source?.stop()
        #if os(macOS)
        host?.stop()
        #endif
    }
}
