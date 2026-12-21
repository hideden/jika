import Combine
import CoreGraphics
import SwiftUI

@MainActor
protocol GuestExchangeChannel: AnyObject {
    func send(_ value: String) async throws
    func receive() async throws -> String
    func close()
}

extension KeyExchangeChannel: GuestExchangeChannel {}

/// A guest session has its own WebRTC peer and never joins the registered-device directory.
@MainActor
final class GuestConnectionModel: ObservableObject {
    static let hiddenScreenDelay = Duration.seconds(10)
    #if os(macOS)
    private var visibleGuestScreens: Set<UUID> = []
    private var hiddenGuestScreen: Task<Void, Never>?
    #endif

    enum Phase {
        case idle, hostInvitation, preparing, viewerOffer, hostApproval, hostAnswer
        case viewerApproval, connecting, connected, ended
    }

    enum Source { case directCamera, transferred, authenticatedExchange }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var peerDisplayName: String?
    private(set) var connectedAt: Date?
    private(set) var signalingKeys: ConnectionSignaling?
    var localPublicKeys: ConnectionPublicKeys? { signalingKeys?.local }
    var peerPublicKeys: ConnectionPublicKeys? { signalingKeys?.peer }
    var signalingProtectionDescription: String {
        isManualGuest ? ConnectionSignaling.manualGuestDescription : ConnectionSignaling.encryptedDescription
    }
    @Published private(set) var isHost = false
    @Published private(set) var outboundCode = ""
    @Published private(set) var keyInvitation: KeyExchangeInvite?
    private(set) var guestKeyMethod: KeyRegistrationMethod = .qr
    @Published private(set) var comparisonCode: String?
    @Published private(set) var requiresComparison = false
    @Published private(set) var isManualGuest = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isSelectingScreen = false
    @Published private(set) var isSharing = false
    @Published private(set) var remoteScreenAvailable = false
    @Published private(set) var isRemoteDisplayAsleep = false
    @Published private(set) var screenAudioEnabled = false
    @Published private(set) var screenAudioMessage: String?
    let microphone: ScreenMicrophoneSession
    var canRequestScreenAudio: Bool {
        !isHost && phase == .connected && !isRemoteDisplayAsleep && (registeredScreenID != nil || remoteScreenAvailable)
    }
    @Published private(set) var receivedImage: CGImage?
    private(set) var receivedVideoCodec: GuestVideoCodec?
    @Published private(set) var activeCursorMode: GuestCursorMode = .embedded
    @Published private(set) var remoteCursorPosition: CGPoint?
    @Published private(set) var videoPreference = ScreenVideoPreference()
    @Published private(set) var transport: Transport
    let registeredScreenID: UUID?
    private var onRegisteredEnd: (() -> Void)?
    @Published private(set) var permitsRemoteControl = false
    @Published private(set) var terminalSession: SessionModel?
    @Published private(set) var canSendRemoteControl = false
    @Published private(set) var directSwipeFingerCounts: Set<Int> = []
    @Published private(set) var supportsDefinitionInput = false
    @Published private(set) var canOfferRemoteControl = false
    @Published private(set) var remoteControlStatus: String?

    private(set) var generation = 0
    private var host: GuestIdentity.Host?
    private var viewer: GuestIdentity.Viewer?
    private var manualViewer: GuestIdentity.ManualViewer?
    private var manualHost: GuestIdentity.ManualHost?
    private var routeConnected = false
    private var manualPeerConfirmed = false
    private var terminalChannelReady = false
    private var pendingSDP: String?
    private var expiresAt: Date?
    var exchangeDeadline: Date? { expiresAt }
    private var expiry: Task<Void, Never>?
    private var openingGuestChannel: Task<any GuestExchangeChannel, Error>?
    private var guestChannel: (any GuestExchangeChannel)?
    private static let answerReceived = "guest-answer-received-v1"
    private var inputChannelAvailable = false
    private var controlGrant: UUID?
    private enum QueuedInput: Equatable {
        case frame(GuestInputFrame)
        case cancel
        #if os(iOS)
        case committedText([GuestInputFrame], target: UUID)
        #endif
    }
    private var inputQueue: [QueuedInput] = []
    private static let inputQueueLimit = 64
    private var inputSender: Task<Void, Never>?
    private var inputDisplayRevision = 0
    private var video: GuestVideoSession?
    private var audioPlayer: ScreenSystemAudioPlayer?
    private var audioRequest: Task<Void, Never>?
    var receivedVideoCounters: GuestVideoSession.ReceiveCounters? { video?.receiveCounters }
    #if os(iOS)
    struct ScreenCheckpoint: Equatable {
        let id: UUID
        let frames: UInt64
        let displayRevision: Int
    }

    // A picture followed by a reset, or a sleep/wake cycle, also ends the
    // foreground wait, even if there is currently no picture on the screen.
    var screenCheckpoint: ScreenCheckpoint? {
        guard !isHost, let id = registeredScreenID, phase == .connected, !isRemoteDisplayAsleep,
              let frames = receivedVideoCounters?.presentedFrames else { return nil }
        return ScreenCheckpoint(id: id, frames: frames, displayRevision: inputDisplayRevision)
    }
    #endif
    private let qualityPreferences: UserDefaults
    private var routeSettings: AnyCancellable?
    private var viewerPreference = ScreenVideoPreference()
    private var qualitySettings: AnyCancellable?
    private var requestedCursorMode: GuestCursorMode = .embedded
    @Published private(set) var inputTargetRevision = UUID()
    #if os(iOS)
    let screenThumbnail: ScreenThumbnailStore
    let keyboardLayout = KeyboardLayoutSession(.screen)
    private var lastPresentedImage: CGImage?
    private var thumbnailNeedsUpdate = false
    private(set) lazy var accessoryInput = ScreenAccessoryInput { [weak self] in self?.enqueueRemoteControl($0) }
    private var cursorSettings: AnyCancellable?
    private var cursorRequest: Task<Void, Never>?
    private var viewerViewport: ScreenVideoViewport?
    private var sentViewerViewport: ScreenVideoViewport?
    private var viewportRequest: Task<Void, Never>?
    #endif
    #if os(macOS)
    @Published private(set) var clipboardEnabled = false
    @Published private(set) var clipboardMessage: String?
    private var clipboardChannel: Transport.ClipboardChannel?
    lazy var screenPasteboard = NSPasteboard.general
    private var clipboard: MacScreenClipboard?
    /// The registered connection this screen runs on. A guest has none, so its files always get Gatekeeper's check.
    private weak var registeredOwner: SessionModel?
    var canSyncClipboard: Bool {
        guard let grant = draftInputGrant else { return false }
        return transport.clipboardGrant == grant
    }
    private var guestWorkspace: TerminalWorkspace?
    private var capture: GuestScreenCapture?
    private var audioSender: ScreenAudioSender?
    private var audioSharingSetting: AnyCancellable?
    /// The host shows this while the viewer is receiving this Mac's sound.
    @Published private(set) var isSendingScreenAudio = false
    private var cursorUpdates: Task<Void, Never>?
    private(set) var sharedDisplay: GuestScreenDisplay?
    // The host can select a sleeping display before Quartz supplies its input geometry.
    var sharingDisplayID: CGDirectDisplayID? { isSharing ? capture?.requestedDisplayID ?? sharedDisplay?.id : nil }
    private(set) var registeredCaptureFailure: String?
    private var displayVisible = false
    private var lastWakeRequest: TimeInterval?
    private var controlForWakeOnly = false
    private var registeredControlRequested = false
    @Published private(set) var guestControlRequested = false
    private var screenInput = GuestScreenInput()
    private var inputRecovery: Task<Void, Never>?
    #endif

    init(qualityPreferences: UserDefaults = .standard, method: GuestExchangeMethod? = nil,
         microphone: ScreenMicrophoneSession? = nil) {
        self.microphone = microphone ?? ScreenMicrophoneSession()
        self.qualityPreferences = qualityPreferences
        #if os(iOS)
        screenThumbnail = ScreenThumbnailStore()
        #endif
        transport = Transport()
        registeredScreenID = nil
        routeSettings = NotificationCenter.default.publisher(for: .connectionRoutesChanged, object: qualityPreferences)
            .sink { [weak self] _ in
                guard let self, phase != .ended else { return }
                // Before the scanner opens a session, use its selected method to dismiss it when disabled.
                let currentMethod: GuestExchangeMethod = phase == .idle ? (method ?? .manual) : (isManualGuest ? .manual : .qr)
                if !currentMethod.isEnabled(in: qualityPreferences) { finish(nil) }
            }
    }

    /// Reuse the camera/codec/input lifecycle but leave the authenticated parent connection intact.
    init(registeredSession: SessionModel, id: UUID, isHost: Bool, preference: ScreenVideoPreference, qualityPreferences: UserDefaults,
         onEnd: @escaping () -> Void) {
        self.qualityPreferences = qualityPreferences
        #if os(iOS)
        screenThumbnail = registeredSession.screenThumbnail
        #endif
        microphone = ScreenMicrophoneSession()
        transport = registeredSession.transport
        registeredScreenID = id
        #if os(macOS)
        registeredOwner = registeredSession
        #endif
        self.isHost = isHost
        onRegisteredEnd = onEnd
        connectedAt = registeredSession.connectedAt
        signalingKeys = registeredSession.signalingKeys
        phase = .connected
        setUpVideoQuality(preference)
        bindMedia(attempt: generation)
        if isHost { followVideoQualitySettings() }
    }

    func startHost() {
        #if os(macOS)
        guard registeredScreenID == nil, GuestExchangeMethod.qr.isEnabled(in: qualityPreferences),
              phase == .idle || phase == .ended else { return }
        do {
            let host = try GuestIdentity.Host()
            begin(isHost: true, expiresAt: host.invitation.expiresAt)
            self.host = host
            outboundCode = host.invitation.token
            phase = .hostInvitation
        } catch {
            errorMessage = error.localizedDescription
        }
        #endif
    }

    #if os(macOS)
    func issueGuestKeyInvitation(_ issue: (String) throws -> KeyExchangeInvite) throws {
        guard GuestExchangeMethod.qr.isEnabled(in: qualityPreferences) else { throw GuestExchangeMethod.Disabled() }
        guard phase == .idle || phase == .ended else { throw GuestIdentity.Failure.wrongPhase }
        startHost()
        guard phase == .hostInvitation else { throw GuestIdentity.Failure.invalidInvitation }
        do {
            let invite = try issue(outboundCode)
            guard invite.mode == .guest, invite.guestCode == outboundCode else { throw GuestIdentity.Failure.invalidInvitation }
            keyInvitation = invite
            guestKeyMethod = invite.method
        } catch {
            finish(error.localizedDescription)
            throw error
        }
    }

    func acceptGuestKeyRequest(_ notice: KeyExchangeNotice, stunURL: String?,
                               open: @escaping @MainActor (KeyExchangeInvite, KeyExchangeNotice) async throws -> any GuestExchangeChannel) async -> Bool {
        guard GuestExchangeMethod.qr.isEnabled(in: qualityPreferences), phase == .hostInvitation, let invite = keyInvitation,
              invite.mode == .guest, invite.accepts(notice) else { return false }
        keyInvitation = nil
        let attempt = generation
        do {
            let channel = try await openGuestChannel(attempt: attempt) { try await open(invite, notice) }
            let offer = try await channel.receive()
            guard generation == attempt else { return false }
            await receive(offer, source: .authenticatedExchange, stunURL: stunURL)
            if phase == .hostInvitation { throw GuestIdentity.Failure.invalidMessage }
            return generation == attempt && phase != .ended
        } catch {
            if generation == attempt && phase != .connected { finish(error.localizedDescription) }
            return false
        }
    }
    #endif

    func joinGuestKeyInvitation(_ code: String, source: Source, stunURL: String?, method: KeyRegistrationMethod = .qr,
                                open: (@MainActor (KeyExchangeInvite) async throws -> any GuestExchangeChannel)? = nil) async {
        guard registeredScreenID == nil, GuestExchangeMethod.qr.isEnabled(in: qualityPreferences),
              phase == .idle || phase == .ended else { return }
        let invite: KeyExchangeInvite
        let attempt = generation + 1 // receive starts the viewer session when the signed guest invitation is valid.
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            invite = try KeyExchangeBridge.readInvite(value, mode: .guest, method: method)
            guard let guestCode = invite.guestCode else { throw GuestIdentity.Failure.invalidInvitation }
            try await startViewer(invitationCode: guestCode, source: source, method: invite.method, stunURL: stunURL)
        } catch APNSGatewayError.invalidQR where method == .code {
            if value.hasPrefix(KeyRegistrationMethod.code.prefix(for: .registration)) {
                errorMessage = L("pairing.code.paste.hint")
            } else {
                errorMessage = L("guest.code.unreadable")
            }
            return
        } catch APNSGatewayError.invalidURL {
            errorMessage = L("invitation.gateway.refused")
            return
        } catch APNSGatewayError.expired where method == .code {
            errorMessage = L("guest.code.expired")
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard generation == attempt, phase == .viewerOffer else { return }
        do {
            let channel = try await openGuestChannel(attempt: attempt) {
                if let open { return try await open(invite) }
                return try await KeyExchangeBridge.openPhone(invite, stunURL: stunURL)
            }
            try await channel.send(outboundCode)
            let answer = try await channel.receive()
            guard generation == attempt else { return }
            await receive(answer, source: .authenticatedExchange, stunURL: stunURL)
            guard generation == attempt else { return }
            guard phase == .viewerApproval || phase == .connecting || phase == .connected else {
                throw GuestIdentity.Failure.invalidMessage
            }
            try await channel.send(Self.answerReceived)
            closeGuestChannel()
        } catch {
            if generation == attempt {
                closeGuestChannel()
                if phase != .connected { finish(error.localizedDescription) }
            }
        }
    }

    private func openGuestChannel(attempt: Int,
                                  open: @escaping @MainActor () async throws -> any GuestExchangeChannel) async throws -> any GuestExchangeChannel {
        let opening = Task { try await open() }
        openingGuestChannel = opening
        let channel = try await withTaskCancellationHandler { try await opening.value } onCancel: { opening.cancel() }
        guard generation == attempt, !Task.isCancelled else { channel.close(); throw CancellationError() }
        openingGuestChannel = nil
        guestChannel = channel
        return channel
    }

    private func closeGuestChannel() {
        openingGuestChannel?.cancel()
        openingGuestChannel = nil
        guestChannel?.close()
        guestChannel = nil
    }

    func startManualOffer(stunURL: String?) async {
        guard registeredScreenID == nil, GuestExchangeMethod.manual.isEnabled(in: qualityPreferences),
              phase == .idle || phase == .ended else { return }
        do {
            let viewer = try GuestIdentity.ManualViewer()
            begin(isHost: false, expiresAt: viewer.expiresAt, manual: true)
            manualViewer = viewer
            phase = .preparing
            let attempt = generation
            do {
                let sdp = try await transport.createGuestOffer(stunURL: stunURL, preference: videoPreference)
                guard generation == attempt else { return }
                outboundCode = try viewer.makeOffer(sdp: sdp)
                phase = .viewerOffer
            } catch {
                if generation == attempt { finish(error.localizedDescription) }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func receiveManualOffer(_ code: String, stunURL: String?) async {
        guard registeredScreenID == nil, GuestExchangeMethod.manual.isEnabled(in: qualityPreferences),
              phase == .idle || phase == .ended || phase == .hostInvitation else { return }
        do {
            let host = try GuestIdentity.ManualHost(offer: code)
            if phase == .hostInvitation { stop() }
            begin(isHost: true, expiresAt: host.expiresAt, manual: true)
            manualHost = host
            phase = .preparing
            let attempt = generation
            do {
                let sdp = try await transport.createGuestAnswer(sdp: host.offerSDP, stunURL: stunURL, deferRemoteCandidates: true)
                guard generation == attempt else { return }
                outboundCode = try host.makeAnswer(sdp: sdp)
                comparisonCode = host.comparisonCode
                phase = .hostApproval
            } catch {
                if generation == attempt { finish(error.localizedDescription) }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func receiveManualAnswer(_ code: String) {
        guard phase == .viewerOffer, let manualViewer, invitationIsCurrent() else { return }
        do {
            pendingSDP = try manualViewer.readAnswer(code)
            comparisonCode = manualViewer.comparisonCode
            outboundCode = ""
            errorMessage = nil
            phase = .viewerApproval
        } catch { handleGuestSignalingError(error) }
    }

    private func startViewer(invitationCode: String, source: Source, method: KeyRegistrationMethod, stunURL: String?) async throws {
        let invitation = try GuestIdentity.readInvitation(invitationCode)
        let viewer = try GuestIdentity.Viewer(invitation: invitation)
        begin(isHost: false, expiresAt: invitation.expiresAt)
        self.viewer = viewer
        guestKeyMethod = method
        requiresComparison = method == .code || source == .transferred
        phase = .preparing
        let attempt = generation
        do {
            let sdp = try await transport.createGuestOffer(stunURL: stunURL, preference: videoPreference)
            guard attempt == generation else { return }
            outboundCode = try viewer.makeOffer(sdp: sdp, requiresComparison: requiresComparison)
            comparisonCode = viewer.comparisonCode
            phase = .viewerOffer
        } catch {
            if attempt == generation { finish(error.localizedDescription) }
        }
    }

    func receive(_ code: String, source: Source, stunURL: String?) async {
        guard registeredScreenID == nil, GuestExchangeMethod.qr.isEnabled(in: qualityPreferences) else { return }
        let token = code.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = nil
        do {
            switch phase {
            case .idle, .ended:
                try await startViewer(invitationCode: token, source: source, method: .qr, stunURL: stunURL)
            case .hostInvitation:
                guard let host else { return }
                let offer = try host.readOffer(token)
                pendingSDP = offer.sdp
                comparisonCode = offer.comparisonCode
                requiresComparison = guestKeyMethod == .code || source == .transferred || offer.requiresComparison
                outboundCode = ""
                phase = .hostApproval
                if !requiresComparison { await approve(stunURL: stunURL) }
            case .viewerOffer:
                guard let viewer else { return }
                pendingSDP = try viewer.readAnswer(token)
                outboundCode = ""
                requiresComparison = requiresComparison || source == .transferred || viewer.hostRequiresComparison
                phase = .viewerApproval
                if !requiresComparison { await approve(stunURL: stunURL) }
            default:
                break
            }
        } catch { handleGuestSignalingError(error) }
    }

    private func handleGuestSignalingError(_ error: Error) {
        let failure = error as NSError
        transport.recordConnectionDiagnostic("connection.guest.signal.failed",
                                             detail: "\(failure.domain) (\(failure.code))\n\(failure.localizedDescription)")
        if let incompatibility = error as? JIKAProtocolVersion.Failure,
           incompatibility == .updateLocal || incompatibility == .updatePeer {
            finish(incompatibility.localizedDescription)
        } else {
            // A bad scan can be retried within the same unexpired invitation.
            errorMessage = error.localizedDescription
        }
    }

    func approve(stunURL: String?) async {
        let attempt = generation
        if isManualGuest && phase == .hostApproval {
            guard comparisonCode != nil, invitationIsCurrent() else { return }
            phase = .hostAnswer
            do {
                try await transport.releaseManualGuestCandidates()
                if generation == attempt { updateManualConnection() }
            } catch {
                if generation == attempt { finish(error.localizedDescription) }
            }
            return
        }
        guard let sdp = pendingSDP else { return }
        guard invitationIsCurrent() else { return }
        do {
            switch phase {
            case .hostApproval:
                guard let host else { return }
                pendingSDP = nil
                phase = .preparing
                let answer = try await transport.createGuestAnswer(sdp: sdp, stunURL: stunURL)
                guard attempt == generation else { return }
                outboundCode = try host.makeAnswer(sdp: answer, requiresComparison: requiresComparison)
                phase = .hostAnswer
                if let channel = guestChannel {
                    try await channel.send(outboundCode)
                    guard try await channel.receive() == Self.answerReceived else { throw GuestIdentity.Failure.invalidMessage }
                    if generation == attempt { closeGuestChannel() }
                }
            case .viewerApproval:
                pendingSDP = nil
                phase = .connecting
                try await transport.acceptAnswer(sdp: sdp)
            default:
                break
            }
        } catch {
            if attempt == generation {
                closeGuestChannel()
                if phase != .connected { finish(error.localizedDescription) }
            }
        }
    }

    private func begin(isHost: Bool, expiresAt: Date, manual: Bool = false) {
        if phase == .ended { transport = Transport() }
        generation += 1
        let attempt = generation
        self.isHost = isHost
        guestKeyMethod = .qr
        setUpVideoQuality(isHost ? ScreenVideoPreference() : ScreenQualityPreferences.receivePreference(in: qualityPreferences))
        isManualGuest = manual
        requiresComparison = manual
        routeConnected = false
        manualPeerConfirmed = false
        terminalChannelReady = false
        GuestDiagnostics.record(isHost ? "host.session.begin" : "viewer.session.begin")
        self.expiresAt = expiresAt
        errorMessage = nil
        transport.onPeerDisplayName = { [weak self] name in
            guard let self, self.generation == attempt, self.phase == .connected,
                  self.peerDisplayName != name else { return }
            self.peerDisplayName = name
        }
        transport.onGuestScreenAvailable = { [weak self] available in
            guard let self, self.generation == attempt, !self.isHost else { return }
            let becameAvailable = available && !self.remoteScreenAvailable
            self.remoteScreenAvailable = available
            if becameAvailable {
                self.requestMissingGuestImage()
                #if os(macOS)
                self.scheduleGuestVideoPauseIfHidden()
                #endif
            }
            if !available {
                self.microphone.stop()
                #if os(macOS)
                self.stopClipboard()
                #endif
                self.setScreenAudioEnabled(false)
                #if os(iOS)
                self.inputTargetRevision = UUID()
                self.clearViewerThumbnail()
                #endif
                self.receivedImage = nil
                self.receivedVideoCodec = nil
                self.remoteCursorPosition = nil
                self.activeCursorMode = .embedded
                self.isRemoteDisplayAsleep = false
            }
        }
        transport.onEvent = { [weak self] event in
            guard let self, self.generation == attempt else { return }
            switch event {
            case .connected:
                self.routeConnected = true
                if self.isManualGuest {
                    self.updateManualConnection()
                } else if self.phase == .hostAnswer || self.phase == .connecting {
                    self.activateGuestServices()
                }
            case .disconnected:
                GuestDiagnostics.record(self.isHost ? "host.transport.disconnected" : "viewer.transport.disconnected")
                self.finish(nil)
            case .failed(let reason):
                GuestDiagnostics.record(self.isHost ? "host.transport.failed" : "viewer.transport.failed")
                self.finish(reason)
            case .terminalReady:
                self.terminalChannelReady = true
                self.terminalSession?.receiveGuestTerminalEvent(event)
            case .terminalClosed:
                self.terminalChannelReady = false
                self.terminalSession?.receiveGuestTerminalEvent(event)
            case .terminal:
                self.terminalSession?.receiveGuestTerminalEvent(event)
            default:
                break
            }
        }
        if manual {
            transport.onGuestManualPeerConfirmed = { [weak self] in
                guard let self, self.generation == attempt, self.phase == .connecting else { return }
                self.manualPeerConfirmed = true
                self.updateManualConnection()
            }
            transport.onGuestControlAvailable = { [weak self] available in
                guard let self, self.generation == attempt else { return }
                self.inputChannelAvailable = available
            }
        } else {
            bindMedia(attempt: attempt)
        }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow))) }
            catch { return }
            guard let self, self.generation == attempt else { return }
            self.finish(GuestIdentity.Failure.expired.localizedDescription)
        }
    }

    private func updateManualConnection() {
        guard routeConnected, isManualGuest else { return }
        if isHost && phase == .hostAnswer {
            guard invitationIsCurrent() else { return }
            phase = .connecting
            sendManualConfirmation()
        } else if phase == .connecting && manualPeerConfirmed {
            activateGuestServices()
            // The host may advertise a terminal or screen grant on a separate SCTP
            // channel. Wait for the viewer's handlers before allowing those sends.
            if !isHost && phase == .connected { sendManualConfirmation() }
        }
    }

    private func sendManualConfirmation() {
        let attempt = generation
        Task {
            guard generation == attempt else { return }
            do { try await transport.confirmManualGuestPeer() }
            catch {
                if generation == attempt { finish(error.localizedDescription) }
            }
        }
    }

    private func activateGuestServices() {
        guard invitationIsCurrent() else { return }
        expiry?.cancel()
        expiry = nil
        signalingKeys = host?.signalingKeys ?? viewer?.signalingKeys ?? manualHost?.signalingKeys ?? manualViewer?.signalingKeys
        connectedAt = .now
        discardExchange()
        if isManualGuest { bindMedia(attempt: generation) }
        startGuestTerminal()
        if terminalChannelReady { terminalSession?.receiveGuestTerminalEvent(.terminalReady) }
        phase = .connected
        requestMissingGuestImage()
        followVideoQualitySettings()
        transport.startDisplayNameExchange()
        GuestDiagnostics.record(isHost ? "host.session.connected" : "viewer.session.connected")
    }

    // A still desktop may already have sent its only picture before the viewer
    // finished activating. Give an in-flight first frame time to reach the display.
    private func requestMissingGuestImage() {
        guard !isHost, phase == .connected, remoteScreenAvailable, receivedImage == nil else { return }
        let attempt = generation
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, self.generation == attempt, self.phase == .connected,
                  self.remoteScreenAvailable, !self.isRemoteDisplayAsleep, self.receivedImage == nil else { return }
            try? await self.transport.requestGuestVideoKeyframe(screenID: self.registeredScreenID)
        }
    }

    private func bindMedia(attempt: Int) {
        #if os(macOS)
        bindClipboard()
        #endif
        bindScreenAudio()
        microphone.bind(transport, screenID: registeredScreenID, isHost: isHost, defaults: qualityPreferences) { [weak self] in
            guard let self, self.phase == .connected else { return false }
            #if os(macOS)
            if self.isHost { return self.isSharing && self.displayVisible && !self.isRemoteDisplayAsleep }
            return self.canRequestScreenAudio && !self.visibleGuestScreens.isEmpty
            #else
            return self.canRequestScreenAudio
            #endif
        }
        transport.onGuestDisplayAsleep = { [weak self] asleep in
            guard let self, !self.isHost, self.generation == attempt, self.phase == .connected,
                  self.isRemoteDisplayAsleep != asleep else { return }
            // A view can already have released its modifiers in response to the
            // video reset. Finish sending that key-up on the current grant.
            self.inputDisplayRevision += 1
            #if os(iOS)
            self.inputTargetRevision = UUID()
            #endif
            self.inputQueue.removeAll { input in
                if case .frame(let frame) = input { return !frame.releasesHeldInput }
                return input != .cancel
            }
            self.isRemoteDisplayAsleep = asleep
            #if os(iOS)
            if asleep { self.accessoryInput.releaseAll() }
            #endif
            if asleep {
                self.microphone.stop()
                #if os(macOS)
                self.stopClipboard()
                #endif
                self.setScreenAudioEnabled(false)
                #if os(iOS)
                self.clearViewerThumbnail()
                #endif
                self.receivedImage = nil
                self.receivedVideoCodec = nil
                self.remoteCursorPosition = nil
                self.activeCursorMode = .embedded
            } else {
                // A stationary desktop may produce just one frame during recorder restart.
                // Ask for it again if the capture and the awake announcement crossed in transit.
                Task { [weak self] in
                    guard let self, self.generation == attempt, !self.isRemoteDisplayAsleep,
                          self.registeredScreenID != nil || self.remoteScreenAvailable else { return }
                    try? await self.transport.requestGuestVideoKeyframe(screenID: self.registeredScreenID)
                }
            }
        }
        video = GuestVideoSession(transport: transport, isHost: isHost, screenID: registeredScreenID, viewerCanReceiveScreen: { [weak self] in
            guard let self, self.generation == attempt, self.phase == .connected, !self.isRemoteDisplayAsleep else { return false }
            return self.registeredScreenID != nil || self.remoteScreenAvailable
        }, onImage: { [weak self] image, cursorMode in
            guard let self, self.generation == attempt, self.phase == .connected, !self.isRemoteDisplayAsleep,
                  self.registeredScreenID != nil || self.remoteScreenAvailable else { return }
            if image != nil, self.receivedImage == nil { GuestDiagnostics.record("viewer.screen.first-image") }
            if self.activeCursorMode != cursorMode { self.activeCursorMode = cursorMode }
            self.receivedImage = image
            #if os(iOS)
            if image == nil { self.endScreenPresentation() }
            #endif
        }, onFailure: { [weak self] message in
            guard let self, self.generation == attempt else { return }
            GuestDiagnostics.record(self.isHost ? "host.video.failed" : "viewer.video.failed")
            self.finish(message)
        })
        if !isHost {
            video?.onDecodedCodec = { [weak self] codec in
                guard let self, self.generation == attempt else { return }
                self.receivedVideoCodec = codec
            }
        }
        if isHost {
            video?.setPreference(videoPreference)
            video?.setViewerViewport(transport.requestedVideoViewport)
            transport.onGuestVideoViewportRequested = { [weak self] viewport in
                guard let self, self.generation == attempt else { return }
                self.video?.setViewerViewport(viewport)
            }
        }
        #if os(iOS)
        video?.onRemoteVideoReset = { [weak self] in
            self?.inputTargetRevision = UUID()
            self?.clearViewerThumbnail()
        }
        #endif
        #if os(macOS)
        if isHost {
            transport.onGuestCursorEmbeddingRequested = { [weak self] embedded in
                guard let self, self.generation == attempt else { return }
                let mode: GuestCursorMode = embedded ? .embedded : .local
                guard self.requestedCursorMode != mode else { return }
                self.requestedCursorMode = mode
                self.stopCursorUpdates()
                self.capture?.setCursorEmbedded(embedded)
            }
        }
        #elseif os(iOS)
        transport.onGuestCursorPosition = { [weak self] point in
            guard let self, self.generation == attempt, self.phase == .connected, !self.isRemoteDisplayAsleep,
                  self.requestedCursorMode == .local, self.registeredScreenID != nil || self.remoteScreenAvailable else { return }
            if self.remoteCursorPosition != point { self.remoteCursorPosition = point }
        }
        #endif
        bindGuestInput(attempt: attempt)
    }

    #if os(macOS)
    func setClipboardEnabled(_ enabled: Bool) {
        guard enabled else { stopClipboard(); return }
        guard !isHost, canSyncClipboard, let grant = draftInputGrant, clipboardChannel == nil else { return }
        let channel = transport.newClipboardChannel(grant: grant)
        installClipboard(channel) // Take the changeCount baseline at the click, before opening the channel.
        Task { [weak self] in
            guard let self, clipboardChannel == channel else { return }
            do { try await transport.openClipboard(channel, screenID: registeredScreenID) }
            catch {
                guard clipboardChannel == channel else { return }
                stopClipboard()
                clipboardMessage = ScreenClipboardFailure.transfer.message
            }
        }
    }

    private func installClipboard(_ channel: Transport.ClipboardChannel) {
        clipboardChannel = channel
        clipboardEnabled = true
        clipboardMessage = nil
        clipboard = MacScreenClipboard(board: screenPasteboard, host: isHost, send: { [weak self] frame in
            guard let self, clipboardChannel == channel, controlGrant == channel.grant else { throw CancellationError() }
            try await transport.sendClipboard(frame, on: channel, screenID: registeredScreenID)
        }, report: { [weak self] failure in
            if self?.clipboardChannel == channel { self?.clipboardMessage = failure?.message }
        }, gatekeeper: { [weak self] in
            self?.registeredOwner?.checksPeerFilesWithGatekeeper ?? true
        })
    }

    private func stopClipboard(closeChannel: Bool = true) {
        clipboard?.stop()
        clipboard = nil
        clipboardEnabled = false
        clipboardMessage = nil
        guard let channel = clipboardChannel else { return }
        clipboardChannel = nil
        if closeChannel {
            Task { [transport, registeredScreenID] in await transport.closeClipboard(channel, screenID: registeredScreenID) }
        }
    }

    private func bindClipboard() {
        transport.onClipboard = { [weak self] channel, event in
            guard let self else { return }
            switch event {
            case .closed:
                if self.clipboardChannel == channel { self.stopClipboard(closeChannel: false) }
            case .opened:
                if self.isHost {
                    guard self.phase == .connected, self.controlGrant == channel.grant, self.permitsRemoteControl,
                          self.isSharing, self.displayVisible, !self.controlForWakeOnly else {
                        Task { [transport = self.transport, screenID = self.registeredScreenID] in
                            await transport.closeClipboard(channel, screenID: screenID)
                        }
                        return
                    }
                    self.stopClipboard(closeChannel: false)
                    self.installClipboard(channel)
                }
                if self.clipboardChannel == channel { self.clipboard?.start() }
            case .frame(let frame):
                if self.clipboardChannel == channel, self.controlGrant == channel.grant { self.clipboard?.receive(frame) }
            }
        }
    }
    #endif

    private func bindScreenAudio() {
        if isHost {
            #if os(macOS)
            audioSender = ScreenAudioSender(transport: transport, screenID: registeredScreenID)
            transport.onScreenAudioRequested = { [weak self] _ in self?.updateHostScreenAudio() }
            // Turning the setting off stops sound that is already being sent.
            audioSharingSetting = NotificationCenter.default.publisher(for: MacScreenSharingPreferences.audioSharingDidChange)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateHostScreenAudio() }
            #endif
            return
        }
        transport.onScreenAudioUnavailable = { [weak self] in
            guard let self, self.screenAudioEnabled else { return }
            self.setScreenAudioEnabled(false)
            self.screenAudioMessage = L("screen.audio.unavailable")
        }
        transport.onScreenAudioPacket = { [weak self] packet in
            guard let self, self.screenAudioEnabled, self.canRequestScreenAudio else { return }
            if self.audioPlayer == nil { self.audioPlayer = ScreenSystemAudioPlayer() }
            do { try self.audioPlayer?.play(packet) }
            catch {
                self.setScreenAudioEnabled(false)
                self.screenAudioMessage = L("screen.audio.playback.failed")
            }
        }
    }

    #if os(macOS)
    /// Guest video shares a transport with the rest of the guest session, so only the video pauses out of view.
    /// A registered screen's view decides whether it closes instead.
    func setGuestScreenVisible(_ visible: Bool, presentation: UUID) {
        guard !isHost, phase == .connected else { return }
        if visible {
            visibleGuestScreens.insert(presentation)
            hiddenGuestScreen?.cancel()
            hiddenGuestScreen = nil
            video?.resumeViewer()
        } else if visibleGuestScreens.remove(presentation) != nil, visibleGuestScreens.isEmpty {
            // Clipboard and video may stay connected in a hidden tab. The
            // microphone always requires an explicit opt-in on a visible screen.
            microphone.stop()
            if registeredScreenID == nil { scheduleGuestVideoPauseIfHidden() }
        }
    }

    /// A registered screen out of view closes to save resources. While it syncs the clipboard,
    /// only its video pauses, so copies keep flowing for as long as the connection lasts.
    func keepsHiddenScreenForClipboard() -> Bool {
        guard registeredScreenID != nil, !isHost, phase == .connected, clipboardEnabled,
              visibleGuestScreens.isEmpty else { return false }
        video?.suspendViewer()
        return true
    }

    private func scheduleGuestVideoPauseIfHidden() {
        guard visibleGuestScreens.isEmpty, remoteScreenAvailable, hiddenGuestScreen == nil else { return }
        hiddenGuestScreen = Task { [weak self] in
            do { try await Task.sleep(for: Self.hiddenScreenDelay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.hiddenGuestScreen = nil
            if self.visibleGuestScreens.isEmpty, self.remoteScreenAvailable, self.phase == .connected {
                self.video?.suspendViewer()
            }
        }
    }
    #endif

    func setScreenAudioEnabled(_ enabled: Bool) {
        guard !isHost, !enabled || canRequestScreenAudio else { return }
        screenAudioMessage = nil
        guard screenAudioEnabled != enabled else { return }
        screenAudioEnabled = enabled
        if !enabled {
            audioPlayer?.stop()
            audioPlayer = nil
        }
        audioRequest?.cancel()
        audioRequest = Task { [weak self, transport, registeredScreenID] in
            guard !Task.isCancelled else { return }
            do { try await transport.requestScreenAudio(enabled, screenID: registeredScreenID) }
            catch {
                guard let self, enabled, !Task.isCancelled, self.screenAudioEnabled else { return }
                self.setScreenAudioEnabled(false)
                self.screenAudioMessage = L("screen.audio.unavailable")
            }
        }
    }

    #if os(iOS)
    /// Only the visible rendering surface supplies frames. Background guest packets can't seed the card.
    func didPresentScreenImage(_ image: CGImage) {
        guard !isHost, phase == .connected, !isRemoteDisplayAsleep,
              registeredScreenID != nil || remoteScreenAvailable, image === receivedImage else { return }
        if let previous = lastPresentedImage {
            if previous !== image { thumbnailNeedsUpdate = true }
        } else {
            screenThumbnail.capture(image)
            thumbnailNeedsUpdate = false
        }
        lastPresentedImage = image
    }

    func endScreenPresentation() {
        guard let image = lastPresentedImage else { return }
        lastPresentedImage = nil
        if thumbnailNeedsUpdate { screenThumbnail.capture(image) }
        thumbnailNeedsUpdate = false
    }

    private func clearViewerThumbnail() {
        lastPresentedImage = nil
        thumbnailNeedsUpdate = false
        screenThumbnail.clear()
    }

    func setViewerViewport(_ viewport: ScreenVideoViewport) {
        guard !isHost, phase != .ended else { return }
        viewerViewport = viewport
        reportViewerViewport()
    }

    private func reportViewerViewport() {
        guard phase == .connected, viewportRequest == nil,
              let viewerViewport, viewerViewport != sentViewerViewport else { return }
        let attempt = generation
        viewportRequest = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == attempt { self.viewportRequest = nil } }
            while self.generation == attempt, !Task.isCancelled,
                  let viewport = self.viewerViewport, self.sentViewerViewport != viewport {
                if self.sentViewerViewport != nil {
                    // Let keyboard animations and pinch gestures settle before reconfiguring the encoder.
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard self.generation == attempt, !Task.isCancelled else { return }
                    if self.viewerViewport != viewport { continue }
                }
                do {
                    try await self.transport.requestVideoViewport(viewport, screenID: self.registeredScreenID)
                } catch {
                    return
                }
                if self.generation == attempt { self.sentViewerViewport = viewport }
            }
        }
    }
    #endif

    private func setUpVideoQuality(_ preference: ScreenVideoPreference) {
        if isHost {
            applySenderLimit(to: preference)
            let attempt = generation
            transport.onGuestVideoQualityRequested = { [weak self] preference in
                guard let self, self.generation == attempt else { return }
                self.applySenderLimit(to: preference)
            }
        } else {
            videoPreference = preference
        }
    }

    private func applySenderLimit(to requested: ScreenVideoPreference) {
        viewerPreference = requested
        let limit = ScreenQualityPreferences.quality(for: .send, in: qualityPreferences)
        let quality = requested.quality.maximumBitRate <= limit.maximumBitRate ? requested.quality : limit
        let next = ScreenVideoPreference(quality: quality, minimumFPS: requested.minimumFPS)
        guard videoPreference != next else { return }
        videoPreference = next
        video?.setPreference(next)
    }

    func followVideoQualitySettings() {
        guard qualitySettings == nil, phase == .connected else { return }
        qualitySettings = NotificationCenter.default.publisher(for: ScreenQualityPreferences.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshVideoQuality() }
        refreshVideoQuality()
        #if os(iOS)
        if !isHost {
            reportViewerViewport()
            cursorSettings = NotificationCenter.default.publisher(for: ScreenCursorPreferences.didChange)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshCursorPreference() }
            refreshCursorPreference()
        }
        #endif
    }

    #if os(iOS)
    private func refreshCursorPreference() {
        let next = ScreenCursorPreferences.mode(in: qualityPreferences)
        guard phase == .connected, requestedCursorMode != next else { return }
        requestedCursorMode = next
        if next == .embedded { remoteCursorPosition = nil }
        guard cursorRequest == nil else { return }
        let attempt = generation
        cursorRequest = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == attempt { self.cursorRequest = nil } }
            while self.generation == attempt, !Task.isCancelled {
                let mode = self.requestedCursorMode
                do { try await self.transport.requestGuestCursorEmbedded(mode == .embedded, screenID: self.registeredScreenID) }
                catch {
                    if self.generation == attempt, self.requestedCursorMode == mode {
                        self.errorMessage = error.localizedDescription
                    }
                }
                if self.requestedCursorMode == mode { return }
            }
        }
    }
    #endif

    private func refreshVideoQuality() {
        guard phase == .connected else { return }
        if isHost {
            applySenderLimit(to: viewerPreference)
            return
        }
        let preference = ScreenQualityPreferences.receivePreference(in: qualityPreferences)
        guard videoPreference != preference else { return }
        videoPreference = preference
        let attempt = generation
        Task { [weak self] in
            guard let self, self.generation == attempt, self.videoPreference == preference else { return }
            do { try await self.transport.requestVideoQuality(preference, screenID: self.registeredScreenID) }
            catch {
                if self.generation == attempt, self.videoPreference == preference {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func startGuestTerminal() {
        let session = SessionModel(guestConnection: self)
        #if os(macOS)
        if isHost {
            // Each guest uses private tabs. Permission changes never attach to the owner's existing shells.
            let workspace = TerminalWorkspace(model: session)
            guestWorkspace = workspace
            session.onPrepareLocalTerminal = { [weak workspace] in workspace?.ensureLocalTerminalForPeer() }
            session.onCreateLocalTerminal = { [weak workspace] in workspace?.createLocalTerminalForPeer() }
            session.onCloseLocalTerminal = { [weak workspace] id in workspace?.closeTab(id) }
            session.onEndGuestTerminals = { [weak workspace] in workspace?.closeAll() }
        }
        #endif
        terminalSession = session
    }

    private func invitationIsCurrent() -> Bool {
        guard let expiresAt, Date() < expiresAt else {
            finish(GuestIdentity.Failure.expired.localizedDescription)
            return false
        }
        return true
    }

    #if os(macOS)
    func startSharing(displayID: CGDirectDisplayID, environment: GuestScreenCapture.Environment = .init(),
                      input: GuestScreenInput? = nil) async {
        guard isHost, phase == .connected, capture == nil else { return }
        if let input { screenInput = input }
        let attempt = generation
        errorMessage = nil
        isSelectingScreen = true
        let capture = GuestScreenCapture(onFrame: { [weak self] pixels, time in
            guard let self, self.generation == attempt, self.isSharing,
                  let capture = self.capture, capture.canAcceptInput else { return }
            let mode: GuestCursorMode = capture.isCursorEmbedded ? .embedded : .local
            self.video?.encode(pixels, at: time, cursorMode: mode)
            if mode == .local { self.startCursorUpdates(for: capture) }
        }, onStart: { [weak self] display in
            guard let self, self.generation == attempt else { return }
            self.captureDidStart(display)
        }, onStop: { [weak self] reason in
            guard let self, self.generation == attempt else { return }
            if self.registeredScreenID != nil {
                let message = reason ?? L("screen.capture.permission.ended")
                self.registeredCaptureFailure = message
                self.finish(message)
                return
            }
            if self.isSharing {
                GuestDiagnostics.record("host.capture.ended-before-session")
                self.capture = nil
                self.stopScreenSharing()
                self.errorMessage = reason
            } else {
                self.capture = nil
                self.isSelectingScreen = false
                self.errorMessage = reason
            }
        }, onVisibility: { [weak self] visible in
            guard let self, self.generation == attempt else { return }
            if !visible, !self.isSharing, self.capture?.isSuspendedForDisplaySleep == true {
                self.isSelectingScreen = false
                self.isSharing = true
                if self.registeredScreenID == nil { self.publishGuestScreenAvailability() }
            }
            self.captureVisibilityChanged(visible)
        }, environment: environment)
        self.capture = capture
        capture.setCursorEmbedded(requestedCursorMode == .embedded)
        capture.start(displayID: displayID)
    }

    private func startCursorUpdates(for capture: GuestScreenCapture) {
        guard cursorUpdates == nil, requestedCursorMode == .local, displayVisible else { return }
        cursorUpdates = Task { [weak self, weak capture] in
            var lastPosition: CGPoint?
            var sentInitialPosition = false
            while !Task.isCancelled {
                guard let self, let capture, self.capture === capture, self.isSharing,
                      self.displayVisible, self.requestedCursorMode == .local else { return }
                let nextSample = ContinuousClock.now + .seconds(GuestGestureUpdates.interval)
                let position = capture.cursorPosition
                if !sentInitialPosition || lastPosition != position {
                    do {
                        if try await self.transport.sendGuestCursorPosition(position, screenID: self.registeredScreenID) {
                            sentInitialPosition = true
                            lastPosition = position
                        }
                    } catch {
                        // A recovering screen channel can retry the latest position on the next tick.
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    }
                }
                do { try await Task.sleep(until: nextSample, clock: .continuous) } catch { return }
            }
        }
    }

    private func stopCursorUpdates() {
        cursorUpdates?.cancel()
        cursorUpdates = nil
    }

    private func captureVisibilityChanged(_ visible: Bool) {
        displayVisible = visible
        if !visible { microphone.stop() }
        updateHostScreenAudio()
        let asleep = !visible && capture?.isSuspendedForDisplaySleep == true
        if !visible {
            stopClipboard()
            stopCursorUpdates()
            video?.suspendCapture()
        }
        if isRemoteDisplayAsleep != asleep {
            isRemoteDisplayAsleep = asleep
            lastWakeRequest = nil
            inputRecovery?.cancel()
            inputRecovery = nil
            screenInput.releaseAllInput()
            remoteControlStatus = nil
            // The wake button can use the existing grant immediately. On resume, queued clicks
            // from before sleep must never land on the newly visible desktop.
            let nextGrant = !asleep && permitsRemoteControl && !controlForWakeOnly ? UUID() : nil
            if let nextGrant { controlGrant = nextGrant }
            // A connection opened during display sleep has only a wake token. Its
            // input grant must be acquired against the first visible desktop.
            if !asleep, visible, controlForWakeOnly, let wakeGrant = controlGrant {
                waitForInputTarget(grant: wakeGrant)
            }
            let attempt = generation
            Task { [weak self] in
                guard let self, self.generation == attempt, self.isRemoteDisplayAsleep == asleep else { return }
                do {
                    if let nextGrant, self.controlGrant == nextGrant {
                        try await self.publishControlGrant(nextGrant)
                    }
                    guard self.generation == attempt, self.isRemoteDisplayAsleep == asleep else { return }
                    try await self.transport.setGuestDisplayAsleep(asleep, screenID: self.registeredScreenID)
                } catch {
                    guard self.generation == attempt, self.isRemoteDisplayAsleep == asleep else { return }
                    if let nextGrant, self.controlGrant == nextGrant { self.revokeHostControl() }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
        if !visible && !asleep { revokeHostControl() }
        updateHostControlAvailability()
    }

    private func updateHostScreenAudio() {
        let requested = phase == .connected && transport.screenAudioRequested
        let permitted = MacScreenSharingPreferences.sharesAudio(in: qualityPreferences)
        let display = requested && permitted && displayVisible ? sharingDisplayID : nil
        audioSender?.setDisplay(display)
        let sending = display != nil && audioSender != nil
        if isSendingScreenAudio != sending { isSendingScreenAudio = sending }
        if requested && !permitted {
            // The viewer sees the same message as when this Mac cannot capture sound.
            Task { [transport, registeredScreenID] in await transport.reportScreenAudioUnavailable(screenID: registeredScreenID) }
        }
    }

    func stopScreenSharing() {
        guard isHost, phase == .connected else { return }
        if registeredScreenID != nil { stop(); return }
        let previous = capture
        stopCursorUpdates()
        capture = nil
        let wasSharing = isSharing
        isSharing = false
        microphone.stop()
        updateHostScreenAudio()
        if wasSharing { publishGuestScreenAvailability() }
        isSelectingScreen = false
        sharedDisplay = nil
        displayVisible = false
        isRemoteDisplayAsleep = false
        lastWakeRequest = nil
        canOfferRemoteControl = false
        revokeHostControl()
        previous?.stop()
        video?.suspendCapture()
    }

    func captureDidStart(_ display: GuestScreenDisplay?) {
        guard isHost, phase == .connected else { return }
        let alreadySharing = isSharing
        isSelectingScreen = false
        isSharing = true
        GuestDiagnostics.record("host.capture.started")
        sharedDisplay = display
        updateHostControlAvailability()
        if registeredScreenID == nil && !alreadySharing { publishGuestScreenAvailability() }
    }

    private func publishGuestScreenAvailability() {
        let attempt = generation
        let available = isSharing
        Task { [weak self] in
            guard let self, self.generation == attempt, self.isSharing == available else { return }
            do { try await self.transport.setGuestScreenAvailable(available) }
            catch {
                guard self.generation == attempt, self.isSharing == available else { return }
                self.errorMessage = error.localizedDescription
                if available { self.stopScreenSharing() }
            }
        }
    }
    #endif

    private func bindGuestInput(attempt: Int) {
        transport.onGuestInputInterrupted = { [weak self] grant in
            guard let self, self.generation == attempt, self.controlGrant == grant else { return }
            self.discardPendingInput()
            self.inputTargetRevision = UUID()
            #if os(iOS)
            self.accessoryInput.grantEnded()
            #endif
            #if os(macOS)
            if self.isHost { self.screenInput.releaseAllInput() }
            #endif
        }
        transport.onGuestControlAvailable = { [weak self] available in
            guard let self, self.generation == attempt else { return }
            if !self.isHost && !available && self.canSendRemoteControl {
                GuestDiagnostics.record("viewer.control.channel-closed")
            }
            self.inputChannelAvailable = available
            if !available { self.clearControl() }
            #if os(macOS)
            if self.isHost { self.updateHostControlAvailability() }
            #endif
        }
        transport.onGuestControlGrant = { [weak self] grant in
            guard let self, self.generation == attempt, !self.isHost, self.phase == .connected else { return }
            let fingerCounts = self.transport.directSwipeFingerCounts(for: grant)
            let supportsDefinition = grant != nil && grant == self.transport.definitionInputGrant
            if self.controlGrant == grant {
                self.directSwipeFingerCounts = self.canSendRemoteControl ? fingerCounts : []
                self.supportsDefinitionInput = self.canSendRemoteControl && supportsDefinition
                return
            }
            self.clearControl()
            if self.inputChannelAvailable {
                self.controlGrant = grant
                self.canSendRemoteControl = grant != nil
                self.directSwipeFingerCounts = fingerCounts
                self.supportsDefinitionInput = supportsDefinition
                GuestDiagnostics.record(grant == nil ? "viewer.control.revoked" : "viewer.control.granted")
            }
        }
        #if os(macOS)
        transport.onGuestInput = { [weak self] grant, frame in
            guard let self, self.generation == attempt, self.phase == .connected, self.isHost,
                  self.isSharing, self.canOfferRemoteControl, self.permitsRemoteControl,
                  self.controlGrant == grant else { return }
            if frame == .wakeDisplay {
                guard self.isRemoteDisplayAsleep, let capture = self.capture, capture.canWakeSelectedDisplay else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let last = self.lastWakeRequest, now - last < 1 { return }
                self.lastWakeRequest = now
                if !capture.wakeSelectedDisplay() {
                    self.remoteControlStatus = L("screen.display.wake.failed")
                }
                return
            }
            guard !self.controlForWakeOnly, self.screenInput.hasGrant else { return }
            if frame.releasesHeldInput {
                _ = self.screenInput.handle(frame)
                return
            }
            guard !self.isRemoteDisplayAsleep, self.capture?.isSuspendedForDisplaySleep != true else { return }
            guard self.capture?.canAcceptInput == true else {
                GuestDiagnostics.record("host.input.rejected.capture-inactive")
                // AVFoundation can stop delivering frames just before the display sleep notice.
                // Drop input during that interval. Capture teardown and invalid grants still end control.
                if self.capture != nil && self.screenInput.grantStillValid {
                    self.screenInput.releaseAllInput()
                } else {
                    self.revokeHostControl()
                }
                return
            }
            guard self.inputRecovery == nil else { return }
            let heldBeforeInput = self.screenInput.hasHeldModifiers || self.screenInput.hasHeldControls
            switch self.screenInput.handle(frame) {
            case .applied:
                if self.remoteControlStatus != nil { self.remoteControlStatus = nil }
            case .temporarilyUnavailable(let reason):
                switch reason {
                case .jikaControlBlocked:
                    if heldBeforeInput || Self.requestsHeldInput(frame) {
                        self.waitForInputTarget(grant: grant)
                    }
                    let message = L("control.app.blocked")
                    if self.remoteControlStatus != message { self.remoteControlStatus = message }
                case .inputInUse:
                    self.waitForInputTarget(grant: grant)
                    self.remoteControlStatus = L("control.device.busy")
                default:
                    if heldBeforeInput || Self.requestsHeldInput(frame) {
                        self.waitForInputTarget(grant: grant)
                    } else {
                        self.remoteControlStatus = L("control.input.send.failed")
                    }
                }
            case .revoked:
                self.remoteControlStatus = L("control.stopped")
                self.revokeHostControl()
            }
        }
        #endif
    }

    #if os(macOS)
    private static func requestsHeldInput(_ frame: GuestInputFrame) -> Bool {
        if case .heldModifiers(let modifiers) = frame { return !modifiers.isEmpty }
        if case .heldControls(let controls) = frame { return !controls.isEmpty }
        return false
    }

    private func waitForInputTarget(grant: UUID) {
        guard inputRecovery == nil else { return }
        GuestDiagnostics.record("host.control.held")
        remoteControlStatus = L("control.input.window.unsupported")
        inputRecovery = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(400)) }
                catch { return }
                guard let self, self.controlGrant == grant,
                      self.registeredControlRequested || self.guestControlRequested else { return }
                if self.capture?.isSuspendedForDisplaySleep == true { continue }
                if self.controlForWakeOnly, !self.screenInput.hasGrant, let display = self.sharedDisplay,
                   self.displayVisible, self.capture?.canAcceptInput == true {
                    _ = self.screenInput.grant(on: display)
                }
                guard self.screenInput.grantStillValid else {
                    self.remoteControlStatus = L("control.stopped")
                    self.revokeHostControl()
                    return
                }
                guard self.screenInput.canResumeInteraction else { continue }
                // Inputs still in transit from the previous window must never reach the new one.
                let freshGrant = UUID()
                self.screenInput.releaseAllInput()
                self.controlGrant = freshGrant
                self.permitsRemoteControl = true
                self.controlForWakeOnly = false
                self.inputRecovery = nil
                self.remoteControlStatus = nil
                do {
                    try await self.publishControlGrant(freshGrant)
                    if self.controlGrant == freshGrant { GuestDiagnostics.record("host.control.resumed") }
                } catch {
                    if self.controlGrant == freshGrant {
                        self.revokeHostControl()
                        self.remoteControlStatus = error.localizedDescription
                    }
                }
                return
            }
        }
    }

    private func updateHostControlAvailability() {
        canOfferRemoteControl = isHost && phase == .connected && isSharing && inputChannelAvailable &&
            ((displayVisible && sharedDisplay != nil) || (isRemoteDisplayAsleep && capture?.canWakeSelectedDisplay == true))
        if (registeredControlRequested || guestControlRequested) && canOfferRemoteControl && !permitsRemoteControl {
            grantConfiguredControl()
        }
        if isSharing && sharedDisplay == nil && !isRemoteDisplayAsleep {
            remoteControlStatus = L("control.display.unknown")
        }
    }

    /// Apply the authenticated peer's setting after the capture and input channel are both ready.
    func setRegisteredControlPolicy(_ allowed: Bool) {
        guard isHost, registeredScreenID != nil else { return }
        registeredControlRequested = allowed
        if allowed {
            if canOfferRemoteControl { grantConfiguredControl() }
        } else {
            revokeHostControl()
            remoteControlStatus = nil
        }
    }

    private func grantConfiguredControl() {
        Task { [weak self] in
            guard let self, self.phase == .connected, self.registeredControlRequested || self.guestControlRequested else { return }
            await self.setRemoteControlAllowed(true)
        }
    }

    func setRemoteControlAllowed(_ allowed: Bool) async {
        if !allowed {
            revokeHostControl()
            remoteControlStatus = nil
            return
        }
        guard isHost, phase == .connected, isSharing, let capture, !permitsRemoteControl,
              registeredScreenID == nil || registeredControlRequested else { return }
        if registeredScreenID == nil { guestControlRequested = true }
        guard inputChannelAvailable else { return }
        guard canOfferRemoteControl else {
            guestControlRequested = false
            return
        }
        guard inputRecovery == nil else { return }
        if isRemoteDisplayAsleep {
            guard capture.canWakeSelectedDisplay else {
                guestControlRequested = false
                return
            }
        } else {
            guard capture.canAcceptInput, let sharedDisplay else {
                guestControlRequested = false
                return
            }
            let rejection = screenInput.initialGrantRejection(for: sharedDisplay)
            if rejection == .accessibilityDenied {
                guestControlRequested = false
                if registeredScreenID == nil { GuestScreenInput.requestAccessibility() }
                remoteControlStatus = L(.permissionAccessibilitySettingsHint(JIKABrand.name))
                return
            }
            guard screenInput.grant(on: sharedDisplay) else {
                guestControlRequested = false
                remoteControlStatus = L("screen.display.unknown")
                return
            }
        }
        let grant = UUID()
        controlGrant = grant
        controlForWakeOnly = isRemoteDisplayAsleep
        permitsRemoteControl = true
        remoteControlStatus = nil
        do { try await publishControlGrant(grant) }
        catch {
            guard controlGrant == grant else { return }
            revokeHostControl()
            remoteControlStatus = error.localizedDescription
        }
    }

    private func publishControlGrant(_ grant: UUID) async throws {
        screenInput.onDirectSwipesUnavailable = { [weak self] in
            Task { [weak self] in
                guard let self, self.controlGrant == grant else { return }
                try? await self.transport.setGuestControlGrant(grant, screenID: self.registeredScreenID, directTrackpad: false)
            }
        }
        try await transport.setGuestControlGrant(grant, screenID: registeredScreenID,
                                                 directTrackpad: !controlForWakeOnly && screenInput.supportsDirectSwipes)
    }

    private func revokeHostControl() {
        guestControlRequested = false
        inputRecovery?.cancel()
        inputRecovery = nil
        guard controlGrant != nil, isHost else { return }
        GuestDiagnostics.record("host.control.revoked")
        clearControl()
        let attempt = generation
        let session = transport
        Task { [weak self] in
            guard let self, self.generation == attempt, self.controlGrant == nil else { return }
            try? await session.setGuestControlGrant(nil, screenID: self.registeredScreenID)
        }
    }
    #endif

    func requestRemoteDisplayWake() {
        enqueueRemoteControl(.wakeDisplay)
    }

    var draftInputGrant: UUID? {
        guard phase == .connected, canSendRemoteControl, !isRemoteDisplayAsleep, receivedImage != nil else { return nil }
        return controlGrant
    }

    #if os(macOS)
    func enqueueViewerInput(_ frame: GuestInputFrame, grant: UUID) {
        // A disappearing view still releases any input it owns on the same grant.
        let releasesInput = frame.releasesHeldInput || frame == .trackpad(.init(phase: .cancelled, contacts: []))
        guard grant == controlGrant, releasesInput || grant == draftInputGrant else { return }
        enqueueRemoteControl(frame)
    }
    #endif

    #if os(iOS)
    var screenInputTarget: UUID? { draftInputGrant == nil ? nil : inputTargetRevision }

    func submitScreenPassword(_ text: String, target: UUID) -> Bool {
        guard PasswordInputEditor.accepts(text) else { return false }
        let frames = ScreenKeyboardResponder.frames(forCommittedText: text)
        return enqueueScreenText(frames + [.key(.returnKey, modifiers: [])], target: target)
    }

    func pasteScreenText(_ text: String, target: UUID) -> Bool {
        enqueueScreenText(ScreenKeyboardResponder.frames(forCommittedText: text), target: target)
    }

    private func enqueueScreenText(_ frames: [GuestInputFrame], target: UUID) -> Bool {
        guard !frames.isEmpty, let grant = draftInputGrant, screenInputTarget == target,
              inputQueue.first != .cancel, inputQueue.count <= Self.inputQueueLimit - 2 else { return false }
        accessoryInput.releaseAll()
        // A whole paste occupies one slot, keeping subsequent input behind its final frame.
        inputQueue.append(.committedText(frames, target: target))
        startInputSender(grant: grant)
        return true
    }

    private func sendScreenText(_ frames: [GuestInputFrame], target: UUID, grant: UUID) async throws {
        nextFrame: for frame in frames {
            while !Task.isCancelled && screenInputTarget == target {
                switch try await transport.guestInputDelivery(frame, grant: grant, screenID: registeredScreenID) {
                case .sent: continue nextFrame
                case .discarded: return
                case .busy:
                    try await Task.sleep(for: .milliseconds(16))
                }
            }
            return
        }
    }
    #endif

    func enqueueRemoteControl(_ frame: GuestInputFrame) {
        guard !isHost, phase == .connected, canSendRemoteControl, frame.isValid, inputQueue.first != .cancel,
              isRemoteDisplayAsleep == (frame == .wakeDisplay) || frame.releasesHeldInput, let grant = controlGrant else { return }
        if case .heldControls = frame, !supportsDefinitionInput { return }
        if case let .trackpad(sample) = frame {
            guard !directSwipeFingerCounts.isEmpty,
                  sample.contacts.isEmpty || directSwipeFingerCounts.contains(sample.contacts.count) else { return }
        }
        if case let .frame(previous)? = inputQueue.last, let combined = frame.coalesced(after: previous) {
            inputQueue[inputQueue.count - 1] = .frame(combined)
        } else if inputQueue.count >= Self.inputQueueLimit {
            // Discard the interrupted sequence. Release keys and drags at the host before
            // the next input, including when a key-up was the frame that exceeded the bound.
            discardPendingInput()
            inputQueue = [.cancel]
            inputTargetRevision = UUID()
            #if os(iOS)
            accessoryInput.grantEnded()
            #endif
            GuestDiagnostics.record("viewer.control.queue-overflow")
        } else {
            inputQueue.append(.frame(frame))
        }
        startInputSender(grant: grant)
    }

    private func startInputSender(grant: UUID) {
        guard inputSender == nil else { return }
        inputSender = Task { [weak self] in await self?.drainInput(grant: grant) }
    }

    private func drainInput(grant: UUID) async {
        while controlGrant == grant, !Task.isCancelled, !inputQueue.isEmpty {
            let input = inputQueue[0]
            // A cancellation stays at the head so the rest of an overflowing burst
            // cannot queue behind it and unexpectedly replay just its tail.
            if input != .cancel { inputQueue.removeFirst() }
            let displayRevision = inputDisplayRevision
            do {
                sendAttempt: while controlGrant == grant, !Task.isCancelled {
                    let handled: Bool
                    switch input {
                    #if os(iOS)
                    case let .committedText(frames, target):
                        try await sendScreenText(frames, target: target, grant: grant)
                        break sendAttempt
                    #endif
                    case .cancel:
                        handled = try await transport.cancelGuestInput(grant: grant, screenID: registeredScreenID)
                        if handled, controlGrant == grant, !Task.isCancelled {
                            inputQueue.removeFirst()
                            #if os(iOS)
                            accessoryInput.grantEnded()
                            #endif
                        }
                    case .frame(let frame):
                        if !frame.releasesHeldInput,
                           displayRevision != inputDisplayRevision || isRemoteDisplayAsleep != (frame == .wakeDisplay) {
                            break sendAttempt
                        }
                        handled = try await transport.sendGuestInput(frame, grant: grant, screenID: registeredScreenID)
                    }
                    if handled { break }
                    try await Task.sleep(for: .milliseconds(16))
                }
            } catch {
                if controlGrant == grant, !Task.isCancelled { stopViewerControl(error.localizedDescription, grant: grant) }
                return
            }
        }
        if controlGrant == grant, !Task.isCancelled { inputSender = nil }
    }

    private func stopViewerControl(_ message: String, grant: UUID) {
        GuestDiagnostics.record("viewer.control.input-send-stopped")
        clearControl()
        remoteControlStatus = message
        let session = transport
        Task { [registeredScreenID] in await session.closeGuestControlChannel(grant: grant, screenID: registeredScreenID) }
    }

    private func clearControl() {
        #if os(iOS)
        inputTargetRevision = UUID()
        accessoryInput.grantEnded()
        #endif
        #if os(macOS)
        stopClipboard()
        controlForWakeOnly = false
        guestControlRequested = false
        inputRecovery?.cancel()
        inputRecovery = nil
        screenInput.revoke()
        #endif
        permitsRemoteControl = false
        canSendRemoteControl = false
        directSwipeFingerCounts = []
        supportsDefinitionInput = false
        controlGrant = nil
        discardPendingInput()
    }

    private func discardPendingInput() {
        inputSender?.cancel()
        inputSender = nil
        inputQueue.removeAll()
    }

    func stop() {
        guard phase != .idle, phase != .ended else { return }
        GuestDiagnostics.record(isHost ? "host.session.local-stop" : "viewer.session.local-stop")
        finish(nil)
    }

    private func discardExchange() {
        manualViewer?.invalidate()
        manualViewer = nil
        manualHost?.invalidate()
        manualHost = nil
        host?.invalidate()
        viewer?.invalidate()
        host = nil
        viewer = nil
        pendingSDP = nil
        expiresAt = nil
        comparisonCode = nil
        outboundCode = ""
        requiresComparison = false
    }

    private func finish(_ reason: String?) {
        microphone.unbind()
        if let reason {
            transport.recordConnectionDiagnostic("connection.guest.failed phase=\(phase)", detail: reason)
        }
        #if os(macOS)
        hiddenGuestScreen?.cancel()
        hiddenGuestScreen = nil
        visibleGuestScreens.removeAll()
        #endif
        generation += 1
        #if os(iOS)
        lastPresentedImage = nil
        keyboardLayout.reset()
        thumbnailNeedsUpdate = false
        if registeredScreenID == nil || reason != nil { screenThumbnail.clear() }
        #endif
        keyInvitation = nil
        guestKeyMethod = .qr
        closeGuestChannel()
        terminalSession?.endGuestTerminal()
        terminalSession = nil
        connectedAt = nil
        signalingKeys = nil
        peerDisplayName = nil
        phase = .ended
        qualitySettings = nil
        requestedCursorMode = .embedded
        activeCursorMode = .embedded
        remoteCursorPosition = nil
        transport.onGuestCursorPosition = nil
        transport.onGuestCursorEmbeddingRequested = nil
        #if os(iOS)
        cursorSettings = nil
        cursorRequest?.cancel()
        cursorRequest = nil
        viewportRequest?.cancel()
        viewportRequest = nil
        viewerViewport = nil
        sentViewerViewport = nil
        #endif
        transport.onGuestVideoQualityRequested = nil
        transport.onGuestVideoViewportRequested = nil
        clearControl()
        canOfferRemoteControl = false
        inputChannelAvailable = false
        remoteControlStatus = nil
        expiry?.cancel()
        expiry = nil
        discardExchange()
        #if os(macOS)
        transport.onClipboard = nil
        guestWorkspace = nil
        stopCursorUpdates()
        sharedDisplay = nil
        displayVisible = false
        capture?.stop()
        capture = nil
        audioSender?.setDisplay(nil)
        audioSender = nil
        audioSharingSetting = nil
        isSendingScreenAudio = false
        #endif
        audioRequest?.cancel()
        audioRequest = nil
        audioPlayer?.stop()
        audioPlayer = nil
        screenAudioEnabled = false
        screenAudioMessage = nil
        transport.onScreenAudioRequested = nil
        transport.onScreenAudioPacket = nil
        transport.onScreenAudioUnavailable = nil
        receivedImage = nil
        receivedVideoCodec = nil
        remoteScreenAvailable = false
        isRemoteDisplayAsleep = false
        isSharing = false
        isSelectingScreen = false
        errorMessage = reason
        video?.stop()
        video = nil
        transport.onGuestControlGrant = nil
        transport.onGuestScreenAvailable = nil
        transport.onGuestDisplayAsleep = nil
        transport.onGuestControlAvailable = nil
        transport.onGuestInputInterrupted = nil
        transport.onGuestInput = nil
        if let onRegisteredEnd {
            self.onRegisteredEnd = nil
            onRegisteredEnd()
        } else if registeredScreenID == nil {
            transport.onPeerDisplayName = nil
            transport.onGuestManualPeerConfirmed = nil
            transport.onEvent = nil
            Task { [transport] in await transport.close() }
        }
    }
}
