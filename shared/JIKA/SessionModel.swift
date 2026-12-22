import CloudKit
import Combine
import CryptoKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

@MainActor
protocol PushRouteStorage {
    func route(for fingerprint: String, direction: APNSRoute.Direction) throws -> APNSRoute?
    func save(_ route: APNSRoute) throws
    func remove(for fingerprint: String, direction: APNSRoute.Direction) throws
    func remove(for fingerprint: String) throws
}

extension APNSRouteStore: PushRouteStorage {}

@MainActor
protocol RegistrationChannel {
    var attempt: UUID { get }
    func send(_ value: String) async throws
    func receive() async throws -> String
    func close()
}

extension KeyExchangeChannel: RegistrationChannel {}

struct IncomingPushExchange: Equatable {
    enum Answer: Equatable {
        case preparing
        case sending(Date)
        case accepted(sentAt: Date, acceptedAt: Date)
        case preparationFailed(at: Date, message: String)
        case failed(sentAt: Date, at: Date, message: String)
        case cancelled(at: Date)
    }

    let id: UUID
    let peerFingerprint: String
    let receivedAt: Date
    fileprivate let generation: UUID
    fileprivate let signalDigest: Data
    var answer: Answer = .preparing

    fileprivate static func digest(_ signal: String) -> Data {
        Data(SHA256.hash(data: Data(signal.utf8)))
    }

    func matchesNotificationSignal(_ signal: String) -> Bool {
        signal.utf8.count <= 4096 && signalDigest == Self.digest(signal)
    }
}

enum LocalDirectRoute: String {
    case hotspot, sameNetwork

    var title: String {
        switch self {
        case .hotspot: L("connection.hotspot.title")
        case .sameNetwork: L("connection.lan.title")
        }
    }
}

struct ConnectionProgress: Equatable {
    enum Stage: Int {
        case discovering, preparing, gathering, sendingOffer, waitingForAnswer, acknowledged, receivedAnswer, connecting, connected
    }

    // One user-visible connection spans several authenticated exchanges.
    // Keep the phase only; no TURN credentials belong in presentation state.
    enum RelayStep: Equatable { case request, connect }

    let method: SessionModel.OutgoingSignalingMethod
    let usesSTUN: Bool
    let fallbackFrom: LocalDirectRoute?
    let afterMissingServerReceipt: Bool
    var relayStep: RelayStep?
    var tryingTURN: Bool { relayStep != nil }
    var stage: Stage

    init(method: SessionModel.OutgoingSignalingMethod, usesSTUN: Bool, stage: Stage = .preparing,
         fallbackFrom: LocalDirectRoute? = nil, afterMissingServerReceipt: Bool = false,
         turn: TURNFallback? = nil) {
        self.method = method
        self.afterMissingServerReceipt = afterMissingServerReceipt
        switch turn {
        case .request: relayStep = .request
        case .connect: relayStep = .connect
        case nil: relayStep = nil
        }
        self.usesSTUN = method.localRoute == nil && usesSTUN && turn == nil
        self.fallbackFrom = method.localRoute == nil ? fallbackFrom : nil
        self.stage = stage
    }
}

@MainActor
final class SessionModel: ObservableObject {
    enum Role {
        case phone, mac

        var pushTopic: String { self == .mac ? APNSGateway.macTopic : APNSGateway.phoneTopic }

        fileprivate var devicePreferencesKey: String { "cloudConnection.v1.\(self == .mac ? "mac" : "phone")" }

        var legacyCloudShareKey: String {
            let container = PrivateCloudKit.containerIdentifier
            // Existing installations of the original container use the unqualified key.
            return container == "iCloud.dev.hideden.jika" ? devicePreferencesKey : devicePreferencesKey + "." + container
        }

        static var current: Self {
            #if os(macOS)
            return .mac
            #else
            return .phone
            #endif
        }
    }

    enum Phase {
        case idle, preparingOffer, awaitingAnswer, preparingAnswer, connecting, connected, ended, resetting
    }

    struct Message: Identifiable {
        let id = UUID()
        let text: String
        let outgoing: Bool
    }

    let role: Role
    let transport: Transport
    lazy var files = FileTransferSession(session: self)
    lazy var browser = BrowserTunnelSession(session: self)
    let isGuestTerminal: Bool
    @Published private(set) var remoteTerminalAllowed = false
    @Published private(set) var remoteTerminalInputAllowed = false
    #if os(iOS)
    let terminalKeyboardLayout = KeyboardLayoutSession(.terminal)
    #endif
    private var guestTerminalConsent = false
    private(set) var guestTerminalInputConsent = false
    var guestTerminalAllowed: Bool {
        isGuestTerminal && (isConnectingToPeer ? remoteTerminalAllowed : guestTerminalConsent)
    }

    @Published private(set) var phase = Phase.idle {
        didSet {
            if oldValue == .connected && phase != .connected, let registration = connectedRegistration, let offerID {
                recentRoutes.disconnected(registration: registration, outgoing: isConnectingToPeer, id: offerID)
                connectedRegistration = nil
            }
            if (phase == .idle || phase == .preparingOffer), connectionRejectionReason != nil {
                connectionRejectionReason = nil
            }
            if oldValue == .awaitingAnswer && phase != .awaitingAnswer {
                pushOfferRetries?.cancel()
                pushOfferRetries = nil
            }
            if phase == .connected || phase == .ended || phase == .resetting {
                turnFallback = nil
                offeredTURN = false
                canRetryTURN = false
                incomingPushDeadline?.cancel()
                incomingPushDeadline = nil
                localICEDeadline?.cancel()
                localICEDeadline = nil
            }
            if phase == .ended || phase == .resetting {
                // A peer can leave before its last ICE update arrives. Don't
                // leave the next foreground attempt blocked on a stale socket.
                serverRequest?.cancel()
                recentRouteHint = nil
                retryConnection = nil
                if !isGuestTerminal {
                    files.disconnected()
                    browser.disconnected()
                }
                if connectionProgress != nil { connectionProgress = nil }
                connectedAt = nil
                signalingKeys = nil
                pushBusy = false
                pushSentAt = nil
                pushConnectStartedAt = nil
                if peerDisplayName != nil { peerDisplayName = nil }
            }
        }
    }
    @Published private(set) var connectionProgress: ConnectionProgress?
    @Published private(set) var signalBook = SignalingBook()
    @Published private(set) var signalSettingsError: String?
    var usesServerSignaling: Bool { registeredConnectionRoute == .signaling }
    private var serverRequest: Task<Void, Error>?
    private(set) var usingIncrementalICE = false
    var forceFullExchange = false
    var recentRouteHint: RecentConnectionRoutes.Hint?
    var retryConnection: ((UUID?, TURNFallback?) -> Void)?
    var turnFallback: TURNFallback?
    private var offeredTURN = false
    private var canRetryTURN = false
    var usingTURN: Bool { phase == .connected && route.hasPrefix("TURN · ") }
    #if os(macOS)
    private lazy var turnHost = MacTURNHost(store: MacTURNStore(defaults: cloudPreferences))
    private var turnPeer: MacTURNHost.Peer?
    private var turnStep: MacTURNHost.Step?
    private var turnControlReply = false
    #endif
    private(set) var reducedPath: JIKAProtocolSDP.ResumePath?
    private var peerSupportsFullRetry = false
    private var connectedRegistration: UUID?
    private var recentRoutes = RecentConnectionRoutes()

    func recentRoute(for fingerprint: String) -> RecentConnectionRoutes.Hint? {
        guard let registration = identity?.browserDataStoreIdentifier(for: fingerprint),
              let hint = recentRoutes.hint(registration: registration, outgoing: true),
              isConnectionRouteEnabled(hint.route) else { return nil }
        if hint.route == .signaling && hint.endpoint != signalEndpoint(for: fingerprint) { return nil }
        return hint
    }
    private var serverDestination: SignalingDestination?
    // An inbound session has no settings book of its own. Remember only the
    // URL selected by its listener, never the listener’s access pass.
    private var incomingServerEndpoint: URL?
    #if os(macOS)
    enum SignalStatus: Equatable {
        case off, noPeers, connecting, listening, retrying, partial, failed(SignalingProblem)
    }
    @Published private(set) var signalStatus: SignalStatus = .off
    private var signalService: MacSignalingService?
    private var sawDisabledExchange = false
    #endif

    private func advanceConnectionProgress(to stage: ConnectionProgress.Stage) {
        // An Answer or an open data channel can arrive before an awaited send returns.
        guard var current = connectionProgress, stage.rawValue > current.stage.rawValue else { return }
        current.stage = stage
        if stage == .connected { current.relayStep = usingTURN ? .connect : nil }
        connectionProgress = current
    }

    private(set) var connectedAt: Date?
    @Published private(set) var peerDisplayName: String?
    private(set) var signalingKeys: ConnectionSignaling?
    var localPublicKeys: ConnectionPublicKeys? { signalingKeys?.local }
    var peerPublicKeys: ConnectionPublicKeys? { signalingKeys?.peer }
    private(set) var signalingProtectionDescription = ConnectionSignaling.encryptedDescription
    @Published private(set) var isConnectingToPeer = false
    @Published private(set) var ownCode = ""
    @Published private(set) var ownFingerprint = ""
    @Published private(set) var incomingProtocolIssue: (peer: String, message: String)?
    @Published private(set) var peerFingerprint: String? {
        didSet {
            #if os(macOS)
            refreshTerminalPeople()
            #endif
        }
    }
    @Published private(set) var identityError: String?
    @Published private(set) var outbound = ""
    @Published private(set) var manualOfferDeadline: Date?
    @Published private(set) var route = ""
    @Published private(set) var messages: [Message] = []
    @Published private(set) var sending = false
    @Published private(set) var error: String?
    @Published private(set) var connectionRejectionReason: PairingIdentity.ConnectionRejectionReason?
    @Published private(set) var cloudStatus: String?
    @Published private(set) var cloudListening = false
    @Published private(set) var cloudBusy = false
    @Published private(set) var pushStatus: String?
    @Published private(set) var pushPairingQR: String?
    @Published private(set) var handshakeRegistration: HandshakeRegistration?
    @Published private(set) var registrationBusy = false
    @Published private(set) var registrationComplete = false
    @Published private(set) var registrationError: String?
    @Published private(set) var registrationCode: String?
    @Published private(set) var registrationFingerprintCheck: RegistrationFingerprintCheck?
    @Published private(set) var pushDeviceTokenAvailable = false
    @Published private(set) var pushBusy = false
    @Published private(set) var incomingPushExchange: IncomingPushExchange?
    private(set) var pushProgress = PushProgressStore()
    private var activePushProgressID: UUID?
    private(set) var registeredConnectionRoute: ConnectionRoute?
    var usesPushSignaling: Bool { registeredConnectionRoute == .apns }
    var localDirectRoute: LocalDirectRoute? {
        switch registeredConnectionRoute {
        case .hotspot: .hotspot
        case .lan: .sameNetwork
        default: nil
        }
    }
    var usesLocalSignaling: Bool { localDirectRoute != nil }
    private var localICEDeadline: Task<Void, Never>?
    private var pushRegistration: (token: String, environment: String)? {
        didSet {
            if oldValue?.token != pushRegistration?.token || oldValue?.environment != pushRegistration?.environment {
                localPushRegistrationChanged()
            }
        }
    }
    private let pushRegistrationChanges = PassthroughSubject<Void, Never>()
    private var pushRegistrationObserver: AnyCancellable?
    private weak var pushSetupOwner: SessionModel?
    private var pushChallenge: UUID?
    private var pushRequest: UUID?
    @Published private(set) var registrationDeadline: Date?
    private var registrationInvite: KeyExchangeInvite?
    private var registrationJob: Task<Bool, Never>?
    private var registrationExpiry: Task<Void, Never>?
    private var registrationChannel: (any RegistrationChannel)?
    private typealias RegisteredPushPeer = (route: APNSRoute, name: String?)
    private struct PendingPushEnrollment {
        let invite: KeyExchangeInvite
        let attempt: UUID
        let local: APNSGateway.LocalRegistration
        let reply: AsyncThrowingStream<RegisteredPushPeer, Error>.Continuation
    }
    private var pendingPushEnrollment: PendingPushEnrollment?
    private var lastEnrollmentReply: (invite: KeyExchangeInvite, notice: KeyExchangeNotice, peer: String, request: URLRequest)?
    typealias SendRegistrationPush = @MainActor (URLRequest) async throws -> Void
    private var sendRegistrationPush: SendRegistrationPush = { request in _ = try await APNSGateway.sendRequest(request) }
    private var joiningRegistration = false
    private var registrationApproval: CheckedContinuation<Void, Error>?
    typealias OpenRegistration = @MainActor (KeyExchangeInvite, KeyExchangeNotice?, PairingIdentity) async throws -> any RegistrationChannel
    private lazy var openRegistration: OpenRegistration = { [weak self] invite, notice, identity in
        if let notice { return try await KeyExchangeBridge.openMac(invite, notice: notice, identity: identity, stunURL: self?.configuredSTUN()) }
        return try await KeyExchangeBridge.openPhone(invite, stunURL: self?.configuredSTUN())
    }
    private(set) var registrationGeneration = UUID()
    private var pushOffersAwaitingRegistration: [(signal: String, receivedAt: Date, progressID: UUID)] = []
    private static let declinedPushOffersKey = "push.declinedOfferDigests.v1"
    private var pushSentAt: ContinuousClock.Instant?
    private var pushConnectStartedAt: ContinuousClock.Instant?
    private var awaitingBilateralAnswer = false
    private var pushOfferRetries: Task<Void, Never>?
    private var incomingPushDeadline: Task<Void, Never>?
    private var pushRouteStore: any PushRouteStorage = APNSRouteStore()
    typealias SendPushSignal = @MainActor (String, Date, APNSRoute, PairingIdentity) async throws -> Void
    private var sendPushSignal: @MainActor (String, Date, APNSRoute, PairingIdentity) async throws -> String? = { signal, expires, route, identity in
        try await APNSGateway.sendReportingDelivery(signal, expires: expires, route: route, identity: identity)
    }
    typealias SendRegisteredAnswer = @MainActor (String, UUID, Date, APNSRoute, PairingIdentity) async throws -> Void
    private var sendPushAnswer: SendRegisteredAnswer = { signal, id, expires, route, identity in
        try await APNSGateway.sendBilateralAnswer(signal, session: id, expires: expires, route: route, identity: identity)
    }
    @Published var personalDevices: [PersonalDevice] = [] {
        didSet { if Set(oldValue.map(\.id)) != Set(personalDevices.map(\.id)) { updateCloudListener() } }
    }
    @Published var personalPairing: PersonalPairingPrompt? {
        didSet { if oldValue != personalPairing { updateCloudListener() } }
    }
    @Published var personalDeviceStatus: String?
    @Published var personalDiscoveryBusy = false {
        didSet { if oldValue != personalDiscoveryBusy { updateCloudListener() } }
    }
    var onIncomingPersonalPairing: (() -> Void)?
    let personalDiscovery: PersonalDiscoveryState
    private var accountChangeObserver: AnyCancellable?
    @Published var pairingInput = ""
    @Published var inbound = ""
    @Published var draft = ""
    @Published var useSTUN = true
    @Published var stunAddress = STUNPortObservation.primaryURL
    private var primaryTerminalChanges: AnyCancellable?
    private(set) lazy var primaryTerminal: RemoteTerminalAttachment = {
        let attachment = makeTerminalAttachment()
        primaryTerminalChanges = attachment.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return attachment
    }()
    // Window viewers share the transport, but each visible shell owns its stream and renderer.
    var workspaceManagesTerminalSelection = false
    private var windowTerminals: [RemoteTerminalAttachment] = []
    private(set) var remoteAttachmentLimit = 1
    private var terminalAttachments: [RemoteTerminalAttachment] {
        [primaryTerminal] + [secondaryTerminal].compactMap { $0 } + windowTerminals
    }

    func newWindowTerminal() -> RemoteTerminalAttachment? {
        guard 1 + windowTerminals.count + (secondaryTerminal == nil ? 0 : 1) < remoteAttachmentLimit else { return nil }
        let attachment = makeTerminalAttachment()
        windowTerminals.append(attachment)
        return attachment
    }

    #if os(macOS)
    func activeTerminalAttachment(for tabID: UUID) -> RemoteTerminalAttachment? {
        terminalAttachments.first { $0.tabID == tabID && $0.state == .active }
    }
    #endif

    func releaseWindowTerminal(_ attachment: RemoteTerminalAttachment) {
        attachment.clear(sendClose: terminalChannelReady)
        windowTerminals.removeAll { $0 === attachment }
    }

    private func clearWindowTerminals(sendClose: Bool) {
        for attachment in windowTerminals { attachment.clear(sendClose: sendClose) }
        windowTerminals.removeAll()
    }

    private var secondaryTerminalChanges: AnyCancellable?
    @Published private(set) var secondaryTerminal: RemoteTerminalAttachment? {
        didSet {
            secondaryTerminalChanges = secondaryTerminal?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    @Published private(set) var remoteTerminalSplitSupported = false
    private(set) var supportsDisplayResume = false
    private var supportsExistingTabLookup = false
    private(set) var terminalState: TerminalState {
        get { primaryTerminal.state }
        set { primaryTerminal.state = newValue }
    }
    var remoteTerminalAppearance: TerminalAppearance? { primaryTerminal.appearance }
    var canFitTerminalToThisDevice: Bool { primaryTerminal.canFitToThisDevice }
    @Published private(set) var registeredScreen: GuestConnectionModel?
    #if os(iOS)
    let screenThumbnail = ScreenThumbnailStore()
    #endif
    @Published private var remoteScreenGrant: UUID?
    var remoteScreenAvailability: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest3($phase, $isConnectingToPeer, $remoteScreenGrant)
            .map { $0 == .connected && $1 && $2 != nil }.removeDuplicates().eraseToAnyPublisher()
    }
    var pendingScreenReturn: PeerToolReturnPermission?
    @Published private(set) var authorizedScreenReturn: PeerToolReturnPermission?
    var remoteScreenAvailable: Bool { phase == .connected && isConnectingToPeer && remoteScreenGrant != nil }
    #if os(macOS)
    @Published private(set) var registeredScreenDisplayID: CGDirectDisplayID?
    @Published private(set) var registeredScreenError: String?
    private var localScreenGrant: UUID?
    private var displayObserver: AnyCancellable?
    private var pendingDisplayCheck: AnyCancellable?
    var resolveReceiverScreenDisplay: (String) -> CGDirectDisplayID? = TerminalPerson.Device.onlineDisplayID(for:)
    private var startRegisteredCapture: (@MainActor (GuestConnectionModel, CGDirectDisplayID) async -> Void)?
    #endif
    @Published private(set) var terminalChannelReady = false
    #if os(iOS)
    @Published private(set) var supportsTerminalAlerts = false
    @Published private(set) var receivedTerminalPermission = false
    @Published private(set) var terminalAlertsEnabled = false
    @Published private(set) var terminalAlertError: String?
    @Published var terminalAlertMessage: APNSGateway.TerminalAlert?
    @Published private var pendingAlertUpdate: UUID?
    private var pendingSubscription: UUID?
    private var pendingAlertPreference: String?
    // A newly enabled subscription isn't committed until the Mac acknowledges it.
    private var uncommittedPreview: UUID?
    private var alertUpdateTimeout: Task<Void, Never>?
    private var refreshAlertRegistrationAfterSave = false
    var savingTerminalAlerts: Bool { pendingAlertUpdate != nil }
    #else
    let terminalAlertSender = TerminalAlertSender()
    var onLocalTerminalAlert: ((TerminalNotice) async throws -> Void)?
    var onLiveTerminalAlert: ((TerminalNotice) -> Void)?
    private var acceptsLiveTerminalAlerts = false
    private var acceptsNotificationActions = false
    private var liveAlertHistory: [(id: UUID, date: ContinuousClock.Instant)] = []
    private(set) var liveAlertChannel = UUID()
    #endif
    @Published private(set) var remoteTabCreationError: String?
    @Published private(set) var remoteTabClosureError: String?
    @Published private var tabsAwaitingClosure: Set<UUID> = []
    @Published private var tabCreationRequest: UUID?
    @Published private var remoteAllowsTabCreation = false
    private enum TabCreationDestination {
        case primary, secondary
        case workspace((UUID) -> Void)
    }
    private var createdTabDestination: TabCreationDestination?
    private var tabCreationTimeout: Task<Void, Never>?
    private static let maxCatalogTabs = 4096
    @Published private(set) var remoteTerminalTabsAvailable = false
    @Published private(set) var remoteTerminalTabs: [TerminalTabInfo] = []
    let viewedTerminalCompletions = ViewedTerminalCompletions()
    #if os(iOS)
    @Published private(set) var remoteTerminalTabDetails: [UUID: TerminalTabDetails] = [:]
    private var terminalDetailViewers: Set<UUID> = []
    #endif
    var selectedRemoteTerminalTabID: UUID? { primaryTerminal.tabID }
    var preferredTerminalTabOnReconnect: UUID?
    var pendingTerminalReturn: PeerToolReturnPermission?
    @Published private(set) var authorizedTerminalReturn: PeerToolReturnPermission?
    var onConnectionInterrupted: (() -> Void)?
    var onTerminalChannelClosed: (() -> Void)?
    var onTerminalDisplayTimeout: (() -> Void)?
    var preserveTerminalSelection: ((UUID) -> Bool)?
    var onViewerToolDenied: ((ViewerResumeTarget.Tool) -> Void)?
    var terminalDisplay: TerminalDisplay { primaryTerminal.display }
    #if os(macOS)
    var onPrepareLocalTerminal: (() -> Void)?
    var onCreateLocalTerminal: (() -> UUID?)?
    var onCloseLocalTerminal: ((UUID) -> Void)?
    var onEndGuestTerminals: (() -> Void)?
    private var createdTabsByRequest: [UUID: UUID] = [:]
    @Published private(set) var terminalPeople: [TerminalPerson] = []
    var deviceListPeople: [TerminalPerson] {
        terminalPeople.compactMap { person in
            var listed = person
            listed.devices.removeAll { $0.isListed != true }
            listed.sharesAppleAccount = listed.devices.contains { confirmedOwnTerminalDevices[$0.id] != nil }
            return listed.devices.isEmpty ? nil : listed
        }
    }
    private weak var deviceListOwner: SessionModel?
    private var concurrentRegisteredReception = false
    // Only a local operator's explicit disconnect populates this bounded, volatile list.
    // Keyed by the authenticated signer AND prior session. A new manual connection has no prior ID.
    private struct StoppedSession {
        let peer: String
        let id: UUID
        let expires: ContinuousClock.Instant
    }
    private var stoppedSessions: [StoppedSession] = []
    private var incomingLocalOfferDigest: Data?
    @Published private(set) var incomingRegisteredSessions: [SessionModel] = []
    private var incomingRegisteredObservations: [ObjectIdentifier: AnyCancellable] = [:]
    @Published private(set) var remoteTerminalPreference = false
    @Published private(set) var allowRemoteTerminal = false
    private(set) var allowRemoteTerminalInput = false
    @Published private(set) var remoteTerminalAttached = false
    private var confirmedOwnTerminalDevices: [String: UUID] = [:]
    private var authenticatedIncomingTerminalPeer: String?
    private enum IncomingCloudAccount {
        case unrelated, checking, bound, revoked
    }
    private var incomingCloudAccount = IncomingCloudAccount.unrelated
    private var localTerminals: [LocalTerminalSession] = []
    private var workspaceHasCapacity = true
    private let terminalProfiles: TerminalProfileStore
    private final class HostedTerminalAttachment {
        let terminal: LocalTerminalSession
        // The local grid owner stays the same across viewer display generations.
        let attachmentID = UUID()
        var displayID: UUID
        var suspended = false
        var needsSnapshot = true
        let usesOutputFlow: Bool
        var profileChanges: AnyCancellable?
        var ready = false
        var unconsumedOutput = 0
        var outputPaused = false
        var queuedBytes = 0
        var queuedFrames = 0
        var outputDeadline: ContinuousClock.Instant?

        init(displayID: UUID, terminal: LocalTerminalSession, usesOutputFlow: Bool) {
            self.displayID = displayID
            self.terminal = terminal
            self.usesOutputFlow = usesOutputFlow
        }
    }
    private var hostedTerminals: [UUID: HostedTerminalAttachment] = [:]
    private var remoteRequestedTerminalTabs = false
    private var viewerWantsTabDetails = false
    private var tabDetailSubscriptions: [UUID: AnyCancellable] = [:]
    private var lastPublishedTerminalTabs: [TerminalTabInfo]?
    private var pendingTerminalCatalog: Task<Void, Never>?
    #endif

    private var identity: PairingIdentity?
    private let identityProvider: @MainActor () throws -> PairingIdentity
    private let outgoingPeerFingerprint: String?
    private let incomingPeerFingerprint: String?
    private(set) var offerID: UUID?
    var replacingConnectionID: UUID?
    private var manualOfferExpiry: Task<Void, Never>?
    private var generation = UUID() {
        didSet {
            pushProgress.record(.cancelled, for: activePushProgressID)
            activePushProgressID = nil
            switch incomingPushExchange?.answer {
            case .preparing, .sending:
                incomingPushExchange?.answer = .cancelled(at: .now)
            default: break
            }
        }
    }
    private var remoteTerminalRequested = false
    private var pendingRemoteTerminalTabs: [TerminalTabInfo] = []
    private var pendingRemoteTerminalTabIDs: Set<UUID> = []
    private var outbox = [TerminalFrame]()
    private var queuedBytes = 0
    private var writer: Task<Void, Never>?
    private var openTimeout: Task<Void, Never>?
    private let injectedCloudStore: (any CloudSignalStore)?
    let cloudPreferences: UserDefaults
    private let cloudPollInterval: Duration?
    private var automaticCloudListeningEnabled = false
    private var cloudListener: Task<Void, Never>?
    private var listeningPeers: Set<String> = []
    private var cloudExchange: Task<Void, Never>?
    private var cloudDeadline: Task<Void, Never>?
    private var cloudRecord: (store: any CloudSignalStore, pair: String, id: UUID)?
    private var lastSeenCloudOffers: [String: UUID] = [:]

    init(role: Role = .current, identityProvider: @escaping @MainActor () throws -> PairingIdentity = { try PairingIdentity() },
         cloudStore: (any CloudSignalStore)? = nil, cloudPollInterval: Duration? = nil,
         cloudPreferences: UserDefaults = .standard,
         personalDirectoryFactory: @escaping @MainActor () -> any PersonalDeviceDirectoryStore = { CloudPersonalDeviceDirectory() },
         outgoingPeerFingerprint: String? = nil, incomingPeerFingerprint: String? = nil,
         terminalProfiles: TerminalProfileStore? = nil,
         pushRouteStore: any PushRouteStorage = APNSRouteStore(), sendPush: SendPushSignal? = nil,
         sendAnswer: SendRegisteredAnswer? = nil,
         openRegistration: OpenRegistration? = nil, sendRegistrationPush: SendRegistrationPush? = nil) {
        transport = Transport()
        #if os(macOS)
        self.terminalProfiles = terminalProfiles ?? .shared
        #endif
        isGuestTerminal = false
        self.pushRouteStore = pushRouteStore
        if let sendPush {
            sendPushSignal = { signal, expires, route, identity in
                try await sendPush(signal, expires, route, identity)
                return nil
            }
        }
        if let sendAnswer { sendPushAnswer = sendAnswer }
        if let sendRegistrationPush { self.sendRegistrationPush = sendRegistrationPush }
        self.role = role
        self.identityProvider = identityProvider
        self.outgoingPeerFingerprint = outgoingPeerFingerprint
        self.incomingPeerFingerprint = incomingPeerFingerprint
        injectedCloudStore = cloudStore
        self.cloudPreferences = cloudPreferences
        self.cloudPollInterval = cloudPollInterval
        personalDiscovery = PersonalDiscoveryState(factory: personalDirectoryFactory, pollInterval: cloudPollInterval)
        if let openRegistration { self.openRegistration = openRegistration }
        transport.onEvent = { [weak self] event in self?.receive(event) }
        transport.onPeerDisplayName = { [weak self] name in self?.receiveDisplayName(name) }
        transport.onFileTransferReady = { [weak self] in self?.files.channelOpened() }
        transport.onFileTransferClosed = { [weak self] in self?.files.disconnected() }
        transport.onFileTransferFrame = { [weak self] frame in self?.files.receive(frame) }
        transport.onBrowserReady = { [weak self] in self?.browser.channelOpened() }
        transport.onBrowserClosed = { [weak self] in self?.browser.disconnected() }
        transport.onBrowserFrame = { [weak self] frame in self?.browser.receive(frame) }
        transport.onRegisteredScreenRequested = { [weak self] id, grant, preference in
            self?.receiveScreenRequest(id, grant: grant, preference: preference)
        }
        transport.onRegisteredScreenGrant = { [weak self] grant in
            guard let self, self.phase == .connected, self.isConnectingToPeer, !self.isGuestTerminal else { return }
            if let pending = self.pendingScreenReturn {
                self.pendingScreenReturn = nil
                if grant != nil, pending.isCurrent { self.authorizedScreenReturn = pending }
            }
            if grant == nil {
                if self.authorizedScreenReturn != nil { self.authorizedScreenReturn = nil }
                self.onViewerToolDenied?(.screen)
            }
            guard self.remoteScreenGrant != grant else { return }
            self.remoteScreenGrant = grant
            #if os(iOS)
            self.screenThumbnail.clear()
            #endif
            self.registeredScreen?.stop()
        }
        transport.onRegisteredScreenClosed = { [weak self] id in
            guard let self, self.registeredScreen?.registeredScreenID == id else { return }
            #if os(iOS)
            self.screenThumbnail.clear()
            #endif
            self.registeredScreen?.stop()
        }
        if outgoingPeerFingerprint == nil && incomingPeerFingerprint == nil {
            // The retired CKShare routes used separate zones. Never restore their routes or queued writes.
            for prefix in Set([role.devicePreferencesKey, role.legacyCloudShareKey]) {
                for suffix in ["", ".pendingKeyCleanup", ".verifiedSharePeers", ".outgoingMacShares", ".knownShares",
                               ".memberBindingsMigrated", ".withdrawals"] {
                    cloudPreferences.removeObject(forKey: prefix + suffix)
                }
            }
            // The retired push progress screen persisted timings under one key per peer.
            let timingPrefix = "apns.socketTimings.v1."
            for key in cloudPreferences.dictionaryRepresentation().keys where key.hasPrefix(timingPrefix) {
                let fingerprint = key.dropFirst(timingPrefix.count)
                if fingerprint.count == 32 && fingerprint.allSatisfy(\.isHexDigit) {
                    cloudPreferences.removeObject(forKey: key)
                }
            }
            accountChangeObserver = NotificationCenter.default.publisher(for: .CKAccountChanged)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.pauseCloudListener()
                    self.lastSeenCloudOffers.removeAll()
                    self.personalAccountDidChange()
                    #if os(macOS)
                    self.revokeTerminalAccountProof()
                    for session in self.incomingRegisteredSessions { session.revokeTerminalAccountProof() }
                    #endif
                    self.armCloudListener()
                }
        }
        loadIdentity()
    }

    /// The authenticated guest session owns this endpoint and dispatches its terminal events.
    init(guestConnection: GuestConnectionModel) {
        transport = guestConnection.transport
        #if os(macOS)
        terminalProfiles = .shared
        #endif
        isGuestTerminal = true
        role = guestConnection.isHost ? .mac : .current
        identityProvider = { throw CocoaError(.featureUnsupported) }
        outgoingPeerFingerprint = nil
        incomingPeerFingerprint = nil
        injectedCloudStore = nil
        cloudPreferences = .standard
        cloudPollInterval = nil
        personalDiscovery = PersonalDiscoveryState(factory: { CloudPersonalDeviceDirectory() }, pollInterval: nil)
        isConnectingToPeer = !guestConnection.isHost
        connectedAt = guestConnection.connectedAt
        signalingKeys = guestConnection.signalingKeys
        signalingProtectionDescription = guestConnection.signalingProtectionDescription
        phase = .connected
    }

    func receiveGuestTerminalEvent(_ event: TransportEvent) {
        guard isGuestTerminal, phase == .connected else { return }
        switch event {
        case .terminalReady, .terminalClosed, .terminal: receive(event)
        default: break
        }
    }

    func endGuestTerminal() {
        guard isGuestTerminal else { return }
        clearTerminal()
        phase = .ended
    }

    deinit {
        serverRequest?.cancel()
        cloudListener?.cancel()
        manualOfferExpiry?.cancel()
        incomingPushDeadline?.cancel()
        localICEDeadline?.cancel()
    }

    private static let waitingForCloudOfferStatus = L("connection.progress.waiting.for.request")

    var cloudListenerIssue: String? {
        cloudListening && cloudStatus != Self.waitingForCloudOfferStatus ? cloudStatus : nil
    }

    var statusText: String {
        switch phase {
        case .idle:              return peerFingerprint == nil ? L("pairing.waiting") : L("connection.waiting")
        case .preparingOffer:    return L("connection.progress.preparing")
        case .awaitingAnswer:    return L("connection.progress.waiting.for.mac")
        case .preparingAnswer:   return L("connection.response.preparing")
        case .connecting:       return L("connection.mac.connecting")
        case .connected:        return usingTURN ? L("connection.route.relayed") : L("connection.active")
        case .ended:            return L("connection.ended.status")
        case .resetting:        return L("connection.disconnecting")
        }
    }

    func loadIdentity() {
        defer { reloadSignalSettings() }
        guard phase == .idle else { return }
        pauseCloudListener()
        defer { armCloudListener() }
        do {
            let loaded = try identityProvider()
            identity = loaded
            ownCode = loaded.pairingCode
            ownFingerprint = loaded.fingerprint
            if let sessionPeer = outgoingPeerFingerprint ?? incomingPeerFingerprint {
                peerFingerprint = loaded.registeredPeerFingerprints.first { $0 == sessionPeer }
            } else {
                peerFingerprint = loaded.peerFingerprint
            }
            identityError = nil
            #if os(macOS)
            if role == .mac, outgoingPeerFingerprint == nil, incomingPeerFingerprint == nil {
                restoreDeviceListHistory(for: loaded)
            }
            #endif
        } catch {
            identity = nil
            ownCode = ""
            ownFingerprint = ""
            peerFingerprint = nil
            #if os(macOS)
            invalidateCachedReceiverPermissions()
            #endif
            identityError = error.localizedDescription
        }
    }

    /// The device keys cannot be read while the device is locked, as when a push starts the app in the background.
    func reloadIdentityIfUnavailable() {
        if identityError != nil { loadIdentity() }
    }

    func pair() {
        guard phase == .idle, !cloudBusy, personalPairing == nil,
              !personalDiscoveryBusy else { return }
        do {
            try savePairingCode(pairingInput)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func savePairingCode(_ code: String, pairingRevision: UUID? = nil) throws {
        guard let identity else { throw CloudFailure(L("pairing.key.load.failed")) }
        try identity.pair(with: code, pairingRevision: pairingRevision)
        reloadSignalSettings()
        pauseCloudListener()
        peerFingerprint = identity.peerFingerprint
        pairingInput = ""
        error = nil
        armCloudListener()
    }

    var registeredPeerFingerprints: [String] { identity?.registeredPeerFingerprints ?? [] }
    var registeredPeerRoles: [(fingerprint: String, direction: PairingIdentity.HandshakeDirection?)] {
        identity?.registeredPeerRoles ?? []
    }

    func canInitiateConnection(to fingerprint: String) -> Bool {
        registeredPeerRoles.contains { $0.fingerprint == fingerprint && $0.direction != .incoming }
    }

    func mcpRegistration(for fingerprint: String) -> UUID? {
        identity?.browserDataStoreIdentifier(for: fingerprint)
    }

    func registeredPeersForRemoval() throws -> [String] {
        guard let identity else { throw CloudFailure(identityError ?? L("pairing.key.load.failed")) }
        return try identity.registeredPeerDataStoreIdentifiers().keys.sorted()
    }

    var browserDataStoreIdentifier: UUID? {
        guard let peer = peerPublicKeys?.fingerprint else { return nil }
        return identity?.browserDataStoreIdentifier(for: peer)
    }

    func makeBrowserBookmarks() -> BrowserBookmarks {
        guard let peer = peerPublicKeys?.fingerprint, let identity else { return BrowserBookmarks() }
        return identity.browserBookmarks(for: peer)
    }

    var browserTabStore: BrowserTabStore? {
        guard let peer = peerPublicKeys?.fingerprint else { return nil }
        return identity?.browserTabStore(for: peer)
    }

    func rememberedDisplayName(for fingerprint: String) -> String? {
        (cloudPreferences.object(forKey: role.devicePreferencesKey + ".deviceName." + fingerprint) as? String)
            .flatMap(DeviceDisplayName.normalized)
    }

    private func receiveDisplayName(_ value: String) {
        guard phase == .connected, !isGuestTerminal,
              let fingerprint = peerPublicKeys?.fingerprint, registeredPeerFingerprints.contains(fingerprint),
              let name = DeviceDisplayName.normalized(value), peerDisplayName != name else { return }
        cloudPreferences.set(name, forKey: role.devicePreferencesKey + ".deviceName." + fingerprint)
        peerDisplayName = name
        #if os(macOS)
        (deviceListOwner ?? self).rememberTerminalDeviceName(name, for: fingerprint)
        #endif
    }

    @discardableResult
    func selectRegisteredPeer(_ fingerprint: String) -> Bool {
        guard outgoingPeerFingerprint == nil, canChangeCloudConnection, let identity else { return false }
        do {
            try identity.selectPeer(fingerprint: fingerprint)
            peerFingerprint = identity.peerFingerprint
            inbound = ""
            error = nil
            armCloudListener()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func forgetPeer() -> Bool {
        guard outgoingPeerFingerprint == nil, phase == .idle, !cloudBusy, personalPairing == nil,
              !personalDiscoveryBusy, let fingerprint = peerFingerprint else { return false }
        do {
            try removeRegistration(fingerprint, announceToAccount: true)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func hasActiveConnection(to fingerprint: String) -> Bool {
        guard !isGuestTerminal, phase != .resetting else { return false }
        if cloudBusy, let record = cloudRecord {
            return record.pair == "\(fingerprint)-\(ownFingerprint)" || record.pair == "\(ownFingerprint)-\(fingerprint)"
        }
        return (cloudBusy || (phase != .idle && phase != .ended)) && peerFingerprint == fingerprint
    }

    func disconnectRegisteredDevice(_ fingerprint: String) async {
        #if os(macOS)
        if let session = incomingRegisteredSession(for: fingerprint) {
            // Record before yielding. Never mark a network loss or normal replacement as a manual stop.
            stoppedSessions.removeAll { $0.expires <= .now }
            for id in [session.offerID, session.replacingConnectionID].compactMap({ $0 }) {
                stoppedSessions.append(StoppedSession(peer: fingerprint, id: id, expires: .now + .seconds(300)))
            }
            if stoppedSessions.count > 256 { stoppedSessions.removeFirst(stoppedSessions.count - 256) }
            await session.reset()
            releaseIncomingRegisteredSession(session)
            return
        }
        #endif
        guard hasActiveConnection(to: fingerprint) else { return }
        await reset()
    }

    @discardableResult
    func unregisterDevice(_ fingerprint: String) async -> String? {
        await withdrawRegistration(fingerprint, announceToAccount: true)
    }

    func applyPersonalRevocation(_ revision: UUID, from fingerprint: String) async {
        guard identity?.recognizesPersonalRevocation(revision, from: fingerprint) == true else { return }
        await withdrawRegistration(fingerprint, announceToAccount: false)
    }

    var personalPairingRevocations: [String: UUID] {
        get throws {
            guard let identity else { throw PairingError.missingPeer }
            return try identity.personalRevocations
        }
    }

    @discardableResult
    private func withdrawRegistration(_ fingerprint: String, announceToAccount: Bool) async -> String? {
        guard outgoingPeerFingerprint == nil else { return L("pairing.peer.required") }
        let active = hasActiveConnection(to: fingerprint)
        // Commit the revocation before yielding. Stop the current connection even if saving fails.
        var removalError: String?
        do { try removeRegistration(fingerprint, announceToAccount: announceToAccount) }
        catch { removalError = error.localizedDescription }
        #if os(macOS)
        if let session = incomingRegisteredSession(for: fingerprint) {
            await session.reset()
            releaseIncomingRegisteredSession(session)
        }
        #endif
        if active { await reset() }
        if let removalError { error = removalError }
        return removalError
    }

    private func removeRegistration(_ fingerprint: String, announceToAccount: Bool) throws {
        handshakeRegistration?.cancel()
        guard let identity else { throw CloudFailure(L("pairing.key.load.failed")) }
        try identity.forgetPeer(fingerprint, announceToAccount: announceToAccount)
        defer { reloadSignalSettings() }
        pauseCloudListener()
        invalidatePersonalPairing(with: fingerprint)
        try? pushRouteStore.remove(for: fingerprint)
        clearPushPairingQR()
        cloudPreferences.removeObject(forKey: role.devicePreferencesKey + ".deviceName." + fingerprint)
        lastSeenCloudOffers.removeValue(forKey: "\(fingerprint)-\(ownFingerprint)")
        #if os(macOS)
        confirmedOwnTerminalDevices.removeValue(forKey: fingerprint)
        updateTerminalPeople { people in
            for index in people.indices { people[index].devices.removeAll { $0.id == fingerprint } }
            people.removeAll { $0.devices.isEmpty }
        }
        NotificationCenter.default.post(name: .browserPermissionChanged, object: fingerprint)
        #endif
        if peerFingerprint == fingerprint || phase == .idle || phase == .ended {
            peerFingerprint = identity.peerFingerprint
        } else {
            objectWillChange.send()
        }
        if announceToAccount { republishPersonalRegistration() }
        armCloudListener()
    }

    func makeOutgoingSession(for fingerprint: String) -> SessionModel? {
        guard outgoingPeerFingerprint == nil, let identity,
              registeredPeerFingerprints.contains(fingerprint) else { return nil }
        let session = SessionModel(role: role, identityProvider: { identity.makeSessionIdentity() },
                                   cloudStore: injectedCloudStore, cloudPollInterval: cloudPollInterval,
                                   cloudPreferences: cloudPreferences, outgoingPeerFingerprint: fingerprint,
                                   pushRouteStore: pushRouteStore,
                                   sendAnswer: sendPushAnswer)
        session.recentRoutes = recentRoutes
        session.followPushRegistration(from: self)
        session.pushProgress = pushProgress
        session.sendPushSignal = sendPushSignal
        #if os(macOS)
        session.deviceListOwner = self
        #endif
        return session
    }

    #if os(macOS)
    func enableConcurrentRegisteredReception() {
        guard role == .mac, !isGuestTerminal, outgoingPeerFingerprint == nil, incomingPeerFingerprint == nil else { return }
        concurrentRegisteredReception = true
        refreshSignalReception()
    }

    func incomingRegisteredSession(for fingerprint: String) -> SessionModel? {
        incomingRegisteredSessions.first { $0.incomingPeerFingerprint == fingerprint && $0.phase != .ended }
    }

    func incomingPushSession(matching signal: String) -> SessionModel? {
        incomingRegisteredSessions.first { $0.canRejectIncomingPushOffer(matching: signal) }
    }

    private func reserveIncomingRegisteredSession(
        for fingerprint: String, identity verifiedIdentity: PairingIdentity, offer: PairingIdentity.VerifiedOffer,
        via route: ConnectionRoute
    ) -> Result<SessionModel, PairingIdentity.ConnectionRejectionReason> {
        let previous = offer.replacing
        stoppedSessions.removeAll { $0.expires <= .now }
        if let previous, stoppedSessions.contains(where: { $0.peer == fingerprint && $0.id == previous }) {
            return .failure(offer.supportsHostStop ? .endedByHost : .alreadyConnected)
        }
        let turnPeer = verifiedIdentity.browserDataStoreIdentifier(for: fingerprint).map {
            MacTURNHost.Peer(registration: $0, route: route, endpoint: route == .signaling ? signalBook.receiver?.endpoint : nil)
        }
        let turnStep: MacTURNHost.Step?
        if offer.sdp == TURNFallback.requestBody {
            turnStep = .request
        } else if (try? JIKAProtocolSDP.readTURN(offer.sdp))?.mode == .relay {
            turnStep = .connect
        } else {
            turnStep = nil
        }
        if let turnStep {
            guard let turnPeer, turnHost.permits(turnStep, for: turnPeer, replacing: previous) else {
                return .failure(.turnUnavailable)
            }
        }
        for ended in incomingRegisteredSessions where ended.phase == .ended {
            releaseIncomingRegisteredSession(ended)
        }
        if let existing = incomingRegisteredSession(for: fingerprint) {
            // Only the registered signer of this exact established connection may hand it off.
            // A delayed request for an older connection cannot evict its replacement.
            let resumesExisting = existing.phase == .connected && previous != nil && existing.offerID == previous
            let pending = existing.phase == .preparingAnswer || existing.phase == .connecting
            let apple = route == .icloud || route == .apns
            let replacesLostAnswer = pending && existing.usesLocalSignaling && (apple || route == .signaling) &&
                existing.replacingConnectionID == previous
            // The Mac can have accepted a full server Offer even if its ACK was
            // lost. Only a verified Apple Offer from this peer can take it over.
            // On reconnect both attempts may name the last connected session.
            let replacesUnacknowledged = pending && apple && existing.usesServerSignaling && previous != nil &&
                (existing.offerID == previous || existing.replacingConnectionID == previous)
            // The same registered signer can replace exactly the unfinished
            // fast attempt. An unrelated or delayed Offer cannot evict a peer.
            let retriesFastAttempt = pending && previous != nil && existing.offerID == previous &&
                (existing.usingIncrementalICE || existing.reducedPath != nil)
            let retriesWithTURN = turnStep != nil && pending && existing.offerID == previous
            guard turnStep != nil ? retriesWithTURN : (resumesExisting || replacesLostAnswer || replacesUnacknowledged || retriesFastAttempt) else {
                return .failure(.alreadyConnected)
            }
            discardIncomingSession(existing)
        }

        if turnStep == nil, let turnPeer { turnHost.beginDirectAttempt(for: turnPeer.registration) }
        let session = SessionModel(role: .mac, identityProvider: { verifiedIdentity },
                                   cloudStore: injectedCloudStore, cloudPollInterval: cloudPollInterval,
                                   cloudPreferences: cloudPreferences, incomingPeerFingerprint: fingerprint,
                                   terminalProfiles: terminalProfiles, pushRouteStore: pushRouteStore,
                                   sendAnswer: sendPushAnswer)
        session.deviceListOwner = self
        session.replacingConnectionID = previous
        session.turnHost = turnHost
        session.turnPeer = turnPeer
        session.turnStep = turnStep
        session.recentRoutes = recentRoutes
        if let registration = verifiedIdentity.browserDataStoreIdentifier(for: fingerprint) {
            session.recentRouteHint = recentRoutes.hint(registration: registration, outgoing: false, replacing: previous)
        }
        session.followPushRegistration(from: self)
        session.pushProgress = pushProgress
        session.useSTUN = useSTUN
        session.stunAddress = stunAddress
        session.onPrepareLocalTerminal = { [weak self] in self?.onPrepareLocalTerminal?() }
        session.onCreateLocalTerminal = { [weak self] in self?.onCreateLocalTerminal?() }
        session.onCloseLocalTerminal = { [weak self] id in self?.onCloseLocalTerminal?(id) }
        session.setLocalTerminals(localTerminals, workspaceHasCapacity: workspaceHasCapacity)
        incomingRegisteredSessions.append(session)
        incomingRegisteredObservations[ObjectIdentifier(session)] = session.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak session] in
                guard let self, let session else { return }
                if session.phase == .ended || (session.phase == .idle && !session.cloudBusy && !session.pushBusy) {
                    self.releaseIncomingRegisteredSession(session)
                } else {
                    self.objectWillChange.send()
                }
            }
        return .success(session)
    }

    private func releaseIncomingRegisteredSession(_ session: SessionModel) {
        incomingRegisteredObservations.removeValue(forKey: ObjectIdentifier(session))
        incomingRegisteredSessions.removeAll { $0 === session }
    }

    // A credential response (or a refusal) has no data channel. Keep only
    // the one-use grant on the listener, never a pending connection.
    private func finishTURNControlReply() {
        guard turnControlReply, phase == .connecting else { return }
        if cloudBusy { finishCloudExchange(clearRecord: false) }
        phase = .ended
    }

    /// Each local connection carries one registered PLS1 Offer and returns one PLS1 Answer.
    func answerLocalOffer(_ token: String, addresses: HotspotICEAddresses, route: LocalDirectRoute = .hotspot) async throws -> String {
        guard isConnectionRouteEnabled(route.connectionRoute) else { throw CancellationError() }
        guard role == .mac, concurrentRegisteredReception,
              let verifier = identity?.makeSessionIdentity(isolatingSelection: true) else { throw PairingError.missingPeer }
        try Task.checkCancellation()
        let offer: PairingIdentity.VerifiedOffer
        do {
            offer = try verifier.readOffer(token)
        } catch let rejection as PairingIdentity.ProtocolRejection {
            try checkLocalReception(for: rejection.fingerprint)
            incomingProtocolIssue = (rejection.fingerprint, rejection.localizedDescription)
            return rejection.token
        }
        guard let fingerprint = verifier.peerFingerprint else { throw PairingError.missingPeer }
        try checkLocalReception(for: fingerprint)
        switch reserveIncomingRegisteredSession(for: fingerprint, identity: verifier, offer: offer, via: route.connectionRoute) {
        case .failure(let reason):
            return try verifier.makeConnectionRejection(id: offer.id, deadline: offer.deadline, reason: reason)
        case .success(let session):
            if incomingProtocolIssue?.peer == fingerprint { incomingProtocolIssue = nil }
            session.registeredConnectionRoute = route.connectionRoute
            session.useSTUN = false
            session.incomingLocalOfferDigest = IncomingPushExchange.digest(token)
            do {
                try await session.answerVerifiedOffer(sdp: offer.sdp, id: offer.id, identity: verifier,
                                                      stun: nil, authenticatedPeer: fingerprint, hotspotAddresses: addresses)
                try Task.checkCancellation()
                guard isConnectionRouteEnabled(route.connectionRoute), session.phase == .connecting,
                      incomingRegisteredSession(for: fingerprint) === session else {
                    throw CancellationError()
                }
                session.startLocalICEDeadline()
                return session.outbound
            } catch {
                if incomingRegisteredSession(for: fingerprint) === session {
                    discardIncomingSession(session)
                }
                throw error
            }
        }
    }

    // For older pairings without a directory entry, the saved push grants distinguish hosts from incoming-only devices.
    func hasIncomingOnlyRegistration(for fingerprint: String) -> Bool {
        do {
            if let direction = try identity?.handshakeDirection(for: fingerprint) { return direction == .incoming }
            guard try hasPairingGrant(for: fingerprint, direction: .incoming) else { return false }
            return try !hasPairingGrant(for: fingerprint, direction: .outgoing)
        } catch {
            return false
        }
    }

    private func checkLocalReception(for fingerprint: String) throws {
        // Push pairing is directional. An outgoing-only registration does not admit its Mac as a viewer.
        if deviceListPeople.contains(where: { $0.devices.contains { $0.id == fingerprint } }) { return }
        if try hasPairingGrant(for: fingerprint, direction: .outgoing),
           try !hasPairingGrant(for: fingerprint, direction: .incoming) {
            throw PairingError.missingPeer
        }
    }

    func discardUndeliveredLocalAnswer(for offer: String) {
        let digest = IncomingPushExchange.digest(offer)
        guard let session = incomingRegisteredSessions.first(where: { $0.incomingLocalOfferDigest == digest }),
              session.phase == .preparingAnswer || session.phase == .connecting else { return }
        discardIncomingSession(session)
    }

    private func discardIncomingSession(_ session: SessionModel) {
        session.phase = .ended
        session.clearRegisteredScreenPermissions()
        session.clearTerminal()
        releaseIncomingRegisteredSession(session)
        Task { await session.reset() }
    }
    #endif

    func canConnectUsingPersonalCloud(to fingerprint: String) -> Bool {
        isConnectionRouteEnabled(.icloud) && canInitiateConnection(to: fingerprint) &&
            personalDevices.contains { $0.id == fingerprint && $0.kind == .mac }
    }

    private var canChangeCloudConnection: Bool {
        phase == .idle && !registrationBusy && !pushBusy && !cloudBusy &&
            personalPairing == nil && !personalDiscoveryBusy
    }

    private func makeCloudStore() -> any CloudSignalStore {
        injectedCloudStore ?? PrivateCloudSignalStore()
    }

    func configuredSTUN() throws -> String? {
        guard useSTUN else { return nil }
        let value = stunAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("stun:"), value.count > 5,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw SettingsError.invalidSTUN
        }
        return value
    }

    func createOffer() async {
        guard canChangeCloudConnection else { return }
        pauseCloudListener()
        defer { armCloudListener() }
        await prepareOffer()
    }

    private func registeredOfferDescription(_ direct: () async throws -> String) async throws -> String {
        let eligible = outgoingPeerFingerprint != nil && !isGuestTerminal &&
            (usesServerSignaling || usesPushSignaling || registeredConnectionRoute == .icloud)
        if let turnFallback {
            guard eligible, forceFullExchange, !usingIncrementalICE, replacingConnectionID != nil else {
                throw TURNError.negotiation
            }
            switch turnFallback {
            case .request: return TURNFallback.requestBody
            case .connect(let server):
                // With a host-only account the relay needs a permission for
                // this viewer's public IP. Keep its configured STUN lookup.
                let stun = server == nil ? try configuredSTUN() : nil
                let sdp = try await transport.turnDescription(server: server, stunURL: stun)
                return try JIKAProtocolSDP.addingTURN(.relay, to: sdp)
            }
        }
        let sdp = try await direct()
        // Keep accelerated attempts unchanged. They already have a bounded
        // retry with full direct ICE, including gateway negotiation.
        guard eligible, !usingIncrementalICE, reducedPath == nil, retryConnection != nil,
              sdp.utf8.count <= JIKAProtocolSDP.maximumSDPBytes - 128 else { return sdp }
        offeredTURN = true
        return try JIKAProtocolSDP.addingTURN(.available, to: sdp)
    }

    private func prepareOffer(hotspotAddresses: HotspotICEAddresses? = nil) async {
        guard phase == .idle, let identity, let peerFingerprint else { return }
        let attempt = generation
        do {
            let stun = hotspotAddresses == nil && turnFallback == nil ? try configuredSTUN() : nil
            setConnectionDirection(outgoing: true)
            phase = .preparingOffer
            advanceConnectionProgress(to: .gathering)
            error = nil
            let resumable = turnFallback == nil && outgoingPeerFingerprint != nil &&
                (registeredConnectionRoute == .apns || registeredConnectionRoute == .icloud)
            if resumable, stun != nil, !forceFullExchange, retryConnection != nil,
               let hint = recentRouteHint, hint.route == registeredConnectionRoute {
                reducedPath = hint.reducedPath
            }
            if reducedPath == .host, let progress = connectionProgress {
                connectionProgress = ConnectionProgress(method: progress.method, usesSTUN: false,
                    stage: progress.stage, fallbackFrom: progress.fallbackFrom,
                    afterMissingServerReceipt: progress.afterMissingServerReceipt)
            }
            let sdp = try await registeredOfferDescription {
                let local = try await transport.createOffer(stunURL: reducedPath == .host ? nil : stun,
                                                            hotspotAddresses: hotspotAddresses, reducedPath: reducedPath)
                return resumable ? try JIKAProtocolSDP.advertisingResume(local, path: reducedPath) : local
            }
            guard attempt == generation, phase == .preparingOffer else { return }
            let offer = try identity.makeOffer(sdp: sdp, to: peerFingerprint, replacing: replacingConnectionID)
            offerID = offer.id
            transport.recordConnectionDiagnostic("connection.signal.offer-prepared session=\(offer.id)")
            outbound = offer.token
            manualOfferDeadline = cloudBusy ? nil : offer.deadline
            phase = .awaitingAnswer
            if let manualOfferDeadline, role == .phone || usesPushSignaling {
                scheduleManualOfferExpiry(at: manualOfferDeadline)
            }
        } catch {
            if attempt == generation, !Task.isCancelled {
                if reducedPath != nil && retryFullExchange() { return }
                await actionFailed(error, beganConnection: phase != .idle)
            }
        }
    }

    func createAnswer() async {
        guard canChangeCloudConnection else { return }
        pauseCloudListener()
        defer { armCloudListener() }
        await prepareAnswer(from: inbound, matching: nil)
    }

    @discardableResult
    private func prepareAnswer(from token: String, matching expectedID: UUID?, from fingerprint: String? = nil) async -> PairingIdentity.ProtocolRejection? {
        guard role == .mac, phase == .idle, let identity, !identity.registeredPeerFingerprints.isEmpty else { return nil }
        let attempt = generation
        do {
            let stun = try configuredSTUN()
            let offer = try identity.readOffer(token.trimmingCharacters(in: .whitespacesAndNewlines), matching: expectedID, from: fingerprint)
            try await answerVerifiedOffer(sdp: offer.sdp, id: offer.id, identity: identity, stun: stun)
        } catch let rejection as PairingIdentity.ProtocolRejection {
            guard attempt == generation, !Task.isCancelled else { return nil }
            error = rejection.localizedDescription
            incomingProtocolIssue = (rejection.fingerprint, rejection.localizedDescription)
            outbound = rejection.token
            phase = .ended
            return rejection
        } catch {
            if attempt == generation, !Task.isCancelled { await actionFailed(error, beganConnection: phase != .idle) }
        }
        return nil
    }

    private func answerVerifiedOffer(sdp: String, id: UUID, identity: PairingIdentity, stun: String?,
                                     authenticatedPeer: String? = nil, hotspotAddresses: HotspotICEAddresses? = nil) async throws {
        let attempt = generation
        incomingProtocolIssue = nil
        let peer = authenticatedPeer ?? identity.peerFingerprint
        peerFingerprint = peer
        offerID = id
        signalingKeys = identity.verifiedSignalingKeys
        #if os(macOS)
        authenticatedIncomingTerminalPeer = peer
        #endif
        setConnectionDirection(outgoing: false)
        phase = .preparingAnswer
        error = nil
        let turn = try JIKAProtocolSDP.readTURN(sdp)
        var answer: String
        if sdp == TURNFallback.requestBody || turn.mode == .relay {
            #if os(macOS)
            guard let turnPeer, let turnStep, !usingIncrementalICE, hotspotAddresses == nil,
                  authenticatedPeer == incomingPeerFingerprint, incomingPeerFingerprint != nil else {
                throw TURNError.negotiation
            }
            do {
                let server = try await turnHost.issue(turnStep, for: turnPeer, replacing: replacingConnectionID, next: id)
                guard attempt == generation, phase == .preparingAnswer else { throw CancellationError() }
                switch turnStep {
                case .request:
                    answer = try TURNFallback.reply(for: server)
                    turnControlReply = true
                case .connect:
                    let local = try await transport.turnDescription(answering: turn.sdp, server: server)
                    answer = try JIKAProtocolSDP.addingTURN(.relay, to: local)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                turnHost.cancel(registration: turnPeer.registration, id: id)
                transport.recordConnectionDiagnostic("connection.turn.failed")
                answer = TURNFallback.failureBody
                turnControlReply = true
            }
            #else
            throw TURNError.negotiation
            #endif
        } else if usingIncrementalICE {
            answer = try await transport.incrementalAnswer(sdp: turn.sdp, stunURL: stun, preferred: recentRouteHint?.localType)
        } else {
            let options = try JIKAProtocolSDP.readResume(turn.sdp)
            peerSupportsFullRetry = options.supported && incomingPeerFingerprint != nil &&
                (registeredConnectionRoute == .apns || registeredConnectionRoute == .icloud)
            // Only mirror a reduction if our network and route still match.
            // Remember the caller's attempt even when our answer uses all candidates.
            reducedPath = peerSupportsFullRetry ? options.path : nil
            let selected = recentRouteHint?.route == registeredConnectionRoute && recentRouteHint?.reducedPath == reducedPath &&
                (stun != nil || reducedPath == .host) ? reducedPath : nil
            let local = try await transport.createAnswer(sdp: options.sdp, stunURL: selected == .host ? nil : stun,
                                                         hotspotAddresses: hotspotAddresses, reducedPath: selected)
            answer = peerSupportsFullRetry ? try JIKAProtocolSDP.advertisingResume(local, path: selected) : local
            #if os(macOS)
            if attempt == generation, phase == .preparingAnswer, turn.mode == .available,
               reducedPath == nil, hotspotAddresses == nil, let turnPeer, authenticatedPeer != nil,
               answer.utf8.count <= JIKAProtocolSDP.maximumSDPBytes - 32, turnHost.offer(to: turnPeer, id: id) {
                answer = try JIKAProtocolSDP.addingTURN(.available, to: answer)
            }
            #endif
        }
        guard attempt == generation, phase == .preparingAnswer else { return }
        transport.recordConnectionDiagnostic("connection.signal.answer-prepared session=\(id)")
        outbound = try identity.makeAnswer(sdp: answer, for: id)
        inbound = ""
        phase = .connecting
    }

    func acceptAnswer() async {
        guard !cloudBusy, !pushBusy else { return }
        await applyAnswer(inbound)
    }

    func acceptsPushAnswer(session: UUID) -> Bool {
        isConnectionRouteEnabled(.apns) && awaitingBilateralAnswer && phase == .awaitingAnswer && session == offerID
    }

    func receivePushAnswer(_ signal: String, session: UUID) async -> Bool {
        guard acceptsPushAnswer(session: session), signal.utf8.count <= 4096 else { return false }
        return await applyAnswer(signal, source: .push)
    }

    private enum AnswerSource { case manual, push }

    @discardableResult
    private func applyAnswer(_ token: String, source: AnswerSource = .manual) async -> Bool {
        guard phase == .awaitingAnswer, let identity, let offerID else { return false }
        let attempt = generation
        do {
            let sdp = try identity.readAnswer(token.trimmingCharacters(in: .whitespacesAndNewlines), for: offerID,
                                              updateSelection: outgoingPeerFingerprint == nil)
            if source == .push {
                pushProgress.record(.pushAnswerReceived, for: activePushProgressID)
                GuestDiagnostics.record("push.answer.notification-received")
            }
            if source != .manual { recordVerifiedPushAnswer() }
            try await acceptVerifiedAnswer(sdp, identity: identity, attempt: attempt)
            return true
        } catch let refusal as PairingIdentity.ConnectionRejectionReason {
            guard attempt == generation, !Task.isCancelled else { return false }
            connectionRejectionReason = refusal
            if source == .push {
                pushProgress.record(.failed(refusal == .endedByHost ? .connectionEnded : .activeSession), for: activePushProgressID)
                pushStatus = refusal.localizedDescription
            }
            awaitingBilateralAnswer = false
            await actionFailed(refusal, beganConnection: true)
            return source == .push
        } catch let failure as JIKAProtocolVersion.Failure {
            // readAnswer first authenticates the peer and matches the pending offer ID.
            guard attempt == generation, !Task.isCancelled else { return false }
            if source == .push {
                pushProgress.record(.failed(.protocolVersion), for: activePushProgressID)
                pushStatus = failure.localizedDescription
            }
            awaitingBilateralAnswer = false
            await actionFailed(failure, beganConnection: true)
            return false
        } catch {
            // The outer session ID routes a notification; only the signed inner Answer
            // authenticates it. An invalid unsolicited push must leave the real wait alive.
            if source == .push, phase == .awaitingAnswer {
                GuestDiagnostics.record("push.answer.notification-ignored")
                return false
            }
            if attempt == generation, !Task.isCancelled {
                if reducedPath != nil && phase == .connecting && retryFullExchange() { return true }
                if phase != .ended { await actionFailed(error, beganConnection: phase != .awaitingAnswer) }
            }
            return false
        }
    }

    private func actionFailed(_ cause: Error, beganConnection: Bool) async {
        let failure = cause as NSError
        let session = offerID.map { " session=\($0)" } ?? ""
        transport.recordConnectionDiagnostic("connection.action.failed phase=\(phase)\(session)",
                                             detail: "\(failure.domain) (\(failure.code))\n\(failure.localizedDescription)")
        error = cause.localizedDescription
        if beganConnection {
            clearManualOfferExpiry()
            clearTerminal()
            phase = .ended
            await transport.close()
        }
    }

    private func acceptVerifiedAnswer(_ sdp: String, identity: PairingIdentity, attempt: UUID) async throws {
        if outgoingPeerFingerprint == nil { peerFingerprint = identity.peerFingerprint }
        signalingKeys = identity.verifiedSignalingKeys
        clearManualOfferExpiry()
        advanceConnectionProgress(to: .receivedAnswer)
        phase = .connecting
        error = nil
        if turnFallback == .request {
            let next = try TURNFallback.readReply(sdp)
            guard restartExchange(turn: next) else { throw TURNError.negotiation }
            return
        }
        if sdp == TURNFallback.failureBody { throw TURNError.unavailable }
        let turn = try JIKAProtocolSDP.readTURN(sdp)
        if case .connect = turnFallback {
            guard turn.mode == .relay else { throw TURNError.negotiation }
        } else {
            guard turn.mode == nil || (turn.mode == .available && offeredTURN) else { throw TURNError.negotiation }
            canRetryTURN = turn.mode == .available
        }
        let options = try JIKAProtocolSDP.readResume(turn.sdp)
        peerSupportsFullRetry = options.supported
        try await transport.acceptAnswer(sdp: options.sdp, turnFallback: canRetryTURN)
        if attempt == generation {
            if reducedPath != nil && phase == .connecting { scheduleFullRetry(after: .milliseconds(1500)) }
            advanceConnectionProgress(to: .connecting)
            inbound = ""
        }
    }

    private func setConnectionDirection(outgoing: Bool) {
        isConnectingToPeer = outgoing
        #if os(macOS)
        updateRemoteTerminalAuthorization()
        #endif
    }

    /// A false result permits the caller to start a new attempt over its usual signaling route.
    func connectUsingLocal(to fingerprint: String, addresses: HotspotICEAddresses, route: LocalDirectRoute = .hotspot,
                           exchange: @MainActor (String) async throws -> String) async -> Bool {
        guard isConnectionRouteEnabled(route.connectionRoute) else { return false }
        guard !Task.isCancelled, role == .phone || route == .sameNetwork, canChangeCloudConnection, !isGuestTerminal,
              outgoingPeerFingerprint == fingerprint, let identity else { return true }
        guard registeredPeerFingerprints.contains(fingerprint) else { return true }
        let attempt = generation
        registeredConnectionRoute = route.connectionRoute
        connectionProgress = ConnectionProgress(method: .local(route), usesSTUN: false)
        await prepareOffer(hotspotAddresses: addresses)
        guard attempt == generation, !Task.isCancelled else { return true }
        guard phase == .awaitingAnswer, let offerID else {
            GuestDiagnostics.record("direct.offer.failed route=\(route.rawValue)")
            return false
        }
        do {
            guard isConnectionRouteEnabled(route.connectionRoute) else { return false }
            advanceConnectionProgress(to: .sendingOffer)
            let answer = try await exchange(outbound)
            guard attempt == generation, !Task.isCancelled, isConnectionRouteEnabled(route.connectionRoute) else { return true }
            guard phase == .awaitingAnswer else { return false }
            GuestDiagnostics.record("direct.answer.received session=\(offerID)")
            let sdp: String
            do {
                sdp = try identity.readAnswer(answer, for: offerID, updateSelection: false)
            } catch let refusal as PairingIdentity.ConnectionRejectionReason {
                connectionRejectionReason = refusal
                await actionFailed(refusal, beganConnection: true)
                return true
            } catch let mismatch as JIKAProtocolVersion.Failure {
                await actionFailed(mismatch, beganConnection: true)
                return true
            }
            try await acceptVerifiedAnswer(sdp, identity: identity, attempt: attempt)
            guard attempt == generation, !Task.isCancelled else { return true }
            if phase == .connecting {
                startLocalICEDeadline()
                for await state in $phase.values where state != .connecting { break }
            }
            if attempt == generation, !Task.isCancelled {
                GuestDiagnostics.record("direct.ice.\(phase == .connected ? "connected" : "failed") route=\(route.rawValue) session=\(offerID)")
            }
            return phase == .connected || attempt != generation || Task.isCancelled
        } catch {
            guard attempt == generation, !Task.isCancelled else { return true }
            GuestDiagnostics.record("direct.exchange.failed route=\(route.rawValue) code=\((error as NSError).code)")
            await actionFailed(error, beganConnection: true)
            return false
        }
    }

    func localOfferDidSend(_ offer: String) {
        guard usesLocalSignaling, phase == .awaitingAnswer, outbound == offer,
              connectionProgress?.stage == .sendingOffer else { return }
        advanceConnectionProgress(to: .waitingForAnswer)
        if let offerID { GuestDiagnostics.record("direct.offer.sent session=\(offerID)") }
    }

    func reportLocalSignalingFailure(_ cause: Error) {
        guard phase == .idle || phase == .ended else { return }
        error = cause.localizedDescription
        phase = .ended
    }

    private func startLocalICEDeadline() {
        localICEDeadline?.cancel()
        localICEDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.usesLocalSignaling, self.phase == .connecting else { return }
            self.localICEDeadline = nil
            await self.actionFailed(CloudFailure(L("transport.exchange.timeout")), beganConnection: true)
        }
    }

    private func scheduleManualOfferExpiry(at deadline: Date) {
        manualOfferExpiry?.cancel()
        manualOfferExpiry = Task { [weak self] in
            while deadline > .now {
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
            }
            guard let self, !Task.isCancelled, self.phase == .awaitingAnswer,
                  self.manualOfferDeadline == deadline else { return }
            if self.usesPushSignaling {
                self.pushProgress.record(.failed(.answerTimeout), for: self.activePushProgressID)
                GuestDiagnostics.record("push.answer.wait-expired")
            }
            self.manualOfferExpiry = nil
            self.manualOfferDeadline = nil
            self.phase = .resetting
            await self.transport.close()
            self.clearConnectionDetails()
            if self.usesPushSignaling {
                self.error = L("connection.mac.response.timeout")
                self.pushStatus = self.error
            } else {
                self.error = L("exchange.offer.expired")
            }
            self.phase = .ended
        }
    }

    private func clearManualOfferExpiry() {
        manualOfferExpiry?.cancel()
        manualOfferExpiry = nil
        manualOfferDeadline = nil
    }

    func isConnectionRouteEnabled(_ route: ConnectionRoute) -> Bool {
        route.isEnabled(in: cloudPreferences)
    }

    func connectionRoutesDidChange() {
        objectWillChange.send()
        reloadSignalSettings()
        if let serverDestination, let identity, usesServerSignaling, phase != .connected,
           (try? SignalingBook.load(identity).permits(serverDestination, identity: identity)) != true,
           phase != .ended, beginReset() {
            Task { await finishReset() }
        }
        updatePersonalDiscoveryRoute()
        updateCloudListener()
        if !isConnectionRouteEnabled(.apns) {
            #if os(iOS)
            // Preserve the subscription preference so enabling APNs can renew it.
            for peer in registeredPeerFingerprints {
                if let id = alertSubscription(for: peer) { TerminalPreviewKeyStore.remove(id) }
            }
            discardPendingPreview()
            #endif
            pushRegistration = nil
            pushDeviceTokenAvailable = false
            if registrationInvite != nil || registrationBusy || lastEnrollmentReply != nil || pushPairingQR != nil {
                cancelKeyRegistration()
            }
            for pending in pushOffersAwaitingRegistration { pushProgress.record(.cancelled, for: pending.progressID) }
            pushOffersAwaitingRegistration.removeAll()
            pushStatus = nil
        }
        #if os(macOS)
        if !isConnectingToPeer, terminalChannelReady { publishTerminalPermission() }
        for session in incomingRegisteredSessions {
            if let route = session.registeredConnectionRoute, !isConnectionRouteEnabled(route) {
                releaseIncomingRegisteredSession(session)
            }
            session.connectionRoutesDidChange()
        }
        #endif
        if let route = registeredConnectionRoute, !isConnectionRouteEnabled(route), phase != .ended, beginReset() {
            Task { await finishReset() }
        }
    }

    func enableAutomaticCloudListening() {
        guard role == .mac else { return }
        automaticCloudListeningEnabled = true
        armCloudListener()
    }

    func stopCloudListening() {
        automaticCloudListeningEnabled = false
        pauseCloudListener()
    }

    private var canListenForCloudOffers: Bool {
        isConnectionRouteEnabled(.icloud) && automaticCloudListeningEnabled && identityError == nil && !pushBusy && !registrationBusy && !cloudBusy &&
            personalPairing == nil && !personalDiscoveryBusy && (phase == .idle || phase == .ended)
    }

    private func updateCloudListener() {
        if canListenForCloudOffers { armCloudListener() }
        else { pauseCloudListener() }
    }

    private func pauseCloudListener() {
        guard let cloudListener else { return }
        cloudListener.cancel()
        self.cloudListener = nil
        listeningPeers.removeAll()
        cloudListening = false
        if !cloudBusy { cloudStatus = nil }
    }

    private func armCloudListener() {
        guard canListenForCloudOffers, !ownFingerprint.isEmpty else { return }
        let registered = Set(registeredPeerRoles.compactMap { $0.direction == .outgoing ? nil : $0.fingerprint })
        guard registered != listeningPeers else { return }
        pauseCloudListener()
        guard !registered.isEmpty else { return }
        listeningPeers = registered
        cloudStatus = Self.waitingForCloudOfferStatus
        cloudListening = true
        cloudListener = watchCloudOffers(from: registered)
    }

    /// An idle listener notices an Offer within ten seconds for up to four registered devices.
    /// Larger lists wait longer, up to the earlier 30 seconds, to stay near 0.4 CloudKit fetches a second.
    static func cloudIdleCap(mailboxes: Int) -> Double {
        min(30, max(10, 2.5 * Double(mailboxes)))
    }

    private func watchCloudOffers(from peers: Set<String>) -> Task<Void, Never> {
        let initialStore = makeCloudStore()
        let mailboxes = peers.sorted().map { (peer: $0, pair: "\($0)-\(ownFingerprint)") }
        let idleCap = Self.cloudIdleCap(mailboxes: mailboxes.count)
        return Task { [weak self, pollInterval = cloudPollInterval] in
            var store = initialStore
            var idleDelay = 2.0
            var needsAccountCheck = true
            while self != nil, !Task.isCancelled {
                do {
                    if needsAccountCheck {
                        try await store.checkAccount()
                        try Task.checkCancellation()
                        needsAccountCheck = false
                    }
                    var mailboxError: Error?
                    for mailbox in mailboxes {
                        do {
                            let signal = try await store.fetch(pair: mailbox.pair)
                            try Task.checkCancellation()
                            if let signal, self?.handleCloudOffer(
                                signal, pair: mailbox.pair, from: mailbox.peer, store: store
                            ) == true {
                                guard !Task.isCancelled else { return }
                                // Concurrent reception keeps this route polling after a handoff.
                                idleDelay = 2
                            }
                        } catch {
                            guard !Task.isCancelled else { return }
                            mailboxError = error
                        }
                    }
                    if let mailboxError { throw mailboxError }
                    self?.updateListenerIssue(nil)
                    try await Task.sleep(for: pollInterval ?? .seconds(idleDelay))
                    idleDelay = min(idleCap, idleDelay * 1.5)
                } catch {
                    guard !Task.isCancelled else { return }
                    let retry = CloudSignalStoreError.retryDelay(for: error)
                    self?.updateListenerIssue(retry == nil ? error.localizedDescription : L("cloud.reconnecting"))
                    let delay = max(retry ?? 30, idleDelay)
                    do { try await Task.sleep(for: pollInterval ?? .seconds(delay)) }
                    catch { return }
                    if let storeError = error as? CloudSignalStoreError, case .accountChanged = storeError,
                       let refreshed = self?.makeCloudStore() {
                        store = refreshed
                    }
                    needsAccountCheck = true
                    idleDelay = min(60, idleDelay * 2)
                }
            }
        }
    }

    private func updateListenerIssue(_ issue: String?) {
        let status = issue ?? Self.waitingForCloudOfferStatus
        if cloudStatus != status { cloudStatus = status }
    }

    private func handleCloudOffer(_ signal: CloudSignal, pair: String, from fingerprint: String, store: any CloudSignalStore) -> Bool {
        guard canListenForCloudOffers, listeningPeers.contains(fingerprint),
              signal.id != lastSeenCloudOffers[pair], signal.answer == nil else { return false }
        lastSeenCloudOffers[pair] = signal.id
        guard signal.expiresAt > Date() else {
            removeCloudRecord(pair: pair, id: signal.id, store: store)
            return false
        }
        #if os(macOS)
        if concurrentRegisteredReception {
            dispatchRegisteredCloudOffer(signal, pair: pair, from: fingerprint, store: store)
            return true
        }
        #endif
        pauseCloudListener()
        cloudRecord = (store, pair, signal.id)
        if phase == .ended {
            // WebRTC disposed the previous connection. Preserve the local shell.
            generation = UUID()
            clearConnectionDetails()
            phase = .idle
        }
        #if os(macOS)
        incomingCloudAccount = .checking
        #endif
        beginCloudExchange(expiresAt: signal.expiresAt, outgoing: false) {
            try await self.answerCloudOffer(signal, pair: pair, from: fingerprint, store: store)
        }
        return true
    }

    #if os(macOS)
    private struct VerifiedCloudOffer {
        let sdp: String
        let identity: PairingIdentity
    }

    private func dispatchRegisteredCloudOffer(_ signal: CloudSignal, pair: String, from fingerprint: String,
                                              store: any CloudSignalStore) {
        guard let verifier = identity?.makeSessionIdentity(isolatingSelection: true) else { return }
        do {
            let offer = try verifier.readOffer(signal.offer, matching: signal.id, from: fingerprint)
            switch reserveIncomingRegisteredSession(for: fingerprint, identity: verifier, offer: offer, via: .icloud) {
            case .success(let session):
                if incomingProtocolIssue?.peer == fingerprint { incomingProtocolIssue = nil }
                session.cloudRecord = (store, pair, signal.id)
                session.incomingCloudAccount = .checking
                let verified = VerifiedCloudOffer(sdp: offer.sdp, identity: verifier)
                session.beginCloudExchange(expiresAt: min(signal.expiresAt, offer.deadline), outgoing: false) {
                    try await session.answerCloudOffer(signal, pair: pair, from: fingerprint, store: store, verifiedOffer: verified)
                }
            case .failure(let reason):
                let answer = try verifier.makeConnectionRejection(id: offer.id, deadline: offer.deadline, reason: reason)
                sendRegisteredCloudRejection(answer, for: signal.id, pair: pair, store: store)
            }
        } catch let rejection as PairingIdentity.ProtocolRejection {
            incomingProtocolIssue = (rejection.fingerprint, rejection.localizedDescription)
            sendRegisteredCloudRejection(rejection.token, for: signal.id, pair: pair, store: store)
        } catch {
            GuestDiagnostics.record("icloud.offer.verification-or-rejection-failed")
        }
    }

    private func sendRegisteredCloudRejection(_ token: String, for id: UUID, pair: String, store: any CloudSignalStore) {
        Task {
            guard isConnectionRouteEnabled(.icloud) else { return }
            do {
                try await store.putAnswer(token, for: id, pair: pair)
                GuestDiagnostics.record("icloud.offer.rejection-sent session=\(id)")
            } catch {
                GuestDiagnostics.record("icloud.offer.rejection-failed session=\(id)")
            }
        }
    }
    #endif

    func connectUsingCloud(fallbackFrom: LocalDirectRoute? = nil, afterMissingServerReceipt: Bool = false) {
        guard isConnectionRouteEnabled(.icloud), canChangeCloudConnection, let peerFingerprint, !ownFingerprint.isEmpty else { return }
        let store = makeCloudStore()
        let pair = "\(ownFingerprint)-\(peerFingerprint)"
        pauseCloudListener()
        connectionProgress = ConnectionProgress(method: .cloud, usesSTUN: useSTUN, fallbackFrom: fallbackFrom,
                                                afterMissingServerReceipt: afterMissingServerReceipt, turn: turnFallback)
        beginCloudExchange(expiresAt: Date().addingTimeInterval(300), outgoing: true) {
            try await self.sendCloudOffer(pair: pair, store: store)
        }
    }

    private struct CloudFailure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    private func beginCloudExchange(expiresAt: Date, outgoing: Bool, operation: @escaping @MainActor () async throws -> Void) {
        registeredConnectionRoute = .icloud
        setConnectionDirection(outgoing: outgoing)
        cloudBusy = true
        error = nil
        cloudStatus = outgoing ? L("cloud.account.checking") : L("connection.response.preparing")
        cloudDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, min(300, expiresAt.timeIntervalSinceNow)))) }
            catch { return }
            await self?.failCloudExchange(L("cloud.exchange.timeout"))
        }
        cloudExchange = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await operation()
            }
            catch {
                guard !Task.isCancelled else { return }
                await self?.failCloudExchange(error.localizedDescription)
            }
        }
    }

    private func sendCloudOffer(pair: String, store: any CloudSignalStore) async throws {
        GuestDiagnostics.record("icloud.offer.preparing")
        try await store.checkAccount()
        try Task.checkCancellation()
        cloudStatus = L("connection.progress.preparing")
        await prepareOffer()
        try Task.checkCancellation()
        guard phase == .awaitingAnswer, let id = offerID else {
            throw CloudFailure(error ?? L("exchange.offer.creation.failed"))
        }
        let signal = CloudSignal(id: id, offer: outbound, expiresAt: Date().addingTimeInterval(300), answer: nil)
        cloudRecord = (store, pair, id)
        cloudStatus = L("connection.progress.sending.request")
        advanceConnectionProgress(to: .sendingOffer)
        // If a reset races with the server save, clear once more after its completion.
        do {
            defer { if Task.isCancelled { removeCloudRecord(pair: pair, id: id, store: store) } }
            try await store.putOffer(signal, pair: pair)
        }
        try Task.checkCancellation()
        cloudStatus = L("connection.progress.waiting.for.mac")
        advanceConnectionProgress(to: .waitingForAnswer)
        GuestDiagnostics.record("icloud.offer.sent session=\(id)")
        while phase == .awaitingAnswer {
            let reply = try await store.fetch(pair: pair)
            try Task.checkCancellation()
            guard let reply, reply.id == id else {
                throw CloudFailure(L("cloud.offer.replaced"))
            }
            if let token = reply.answer {
                GuestDiagnostics.record("icloud.answer.received session=\(id)")
                cloudStatus = L("connection.mac.connecting")
                await applyAnswer(token)
                try Task.checkCancellation()
                guard phase == .connecting || phase == .connected else {
                    throw CloudFailure(error ?? L("exchange.answer.verification.failed"))
                }
                return
            }
            try await Task.sleep(for: cloudPollInterval ?? .seconds(1.5))
        }
    }

    private func answerCloudOffer(_ signal: CloudSignal, pair: String, from fingerprint: String, store: any CloudSignalStore) async throws {
        GuestDiagnostics.record("icloud.offer.received session=\(signal.id)")
        if let rejection = await prepareAnswer(from: signal.offer, matching: signal.id, from: fingerprint) {
            try Task.checkCancellation()
            try await store.putAnswer(rejection.token, for: signal.id, pair: pair)
            try Task.checkCancellation()
            // The initiating device clears this record after it has read our reply.
            finishCloudExchange(clearRecord: false)
            armCloudListener()
            return
        }
        try await completeCloudAnswer(signal, pair: pair, store: store)
    }

    #if os(macOS)
    private func answerCloudOffer(_ signal: CloudSignal, pair: String, from fingerprint: String, store: any CloudSignalStore,
                                  verifiedOffer: VerifiedCloudOffer) async throws {
        GuestDiagnostics.record("icloud.offer.received session=\(signal.id)")
        try await answerVerifiedOffer(sdp: verifiedOffer.sdp, id: signal.id, identity: verifiedOffer.identity,
                                      stun: configuredSTUN(), authenticatedPeer: fingerprint)
        try await completeCloudAnswer(signal, pair: pair, store: store)
        finishTURNControlReply()
    }
    #endif

    private func completeCloudAnswer(_ signal: CloudSignal, pair: String, store: any CloudSignalStore) async throws {
        try Task.checkCancellation()
        guard phase == .connecting, !outbound.isEmpty else {
            throw CloudFailure(error ?? L("exchange.peer.offer.failed"))
        }
        #if os(macOS)
        let sameAccount = try? await store.confirmsSameAppleAccount()
        try Task.checkCancellation()
        if incomingCloudAccount == .checking {
            incomingCloudAccount = sameAccount == false ? .unrelated : .bound
            if sameAccount == true, let authenticatedIncomingTerminalPeer {
                markTerminalDeviceAsSameAccount(authenticatedIncomingTerminalPeer)
            }
        }
        #endif
        cloudStatus = L("connection.progress.sending.response")
        try await store.putAnswer(outbound, for: signal.id, pair: pair)
        GuestDiagnostics.record("icloud.answer.sent session=\(signal.id)")
        try Task.checkCancellation()
        cloudStatus = L("connection.progress.establishing")
    }

    private func removeCloudRecord(pair: String, id: UUID, store: any CloudSignalStore) {
        Task { try? await store.clear(attempt: id, pair: pair) }
    }

    private func finishCloudExchange(clearRecord: Bool = true) {
        cloudDeadline?.cancel()
        cloudDeadline = nil
        cloudExchange?.cancel()
        cloudExchange = nil
        cloudBusy = false
        cloudStatus = nil
        if let record = cloudRecord {
            if clearRecord { removeCloudRecord(pair: record.pair, id: record.id, store: record.store) }
            cloudRecord = nil
        }
    }

    private func failCloudExchange(_ reason: String) async {
        guard cloudBusy else { return }
        generation = UUID()
        let attempt = generation
        error = reason
        // Disable further attempts while the old transport is being closed.
        let beganTransport = phase != .idle && phase != .ended
        if beganTransport { clearTerminal() }
        phase = .resetting
        finishCloudExchange()
        if beganTransport { await transport.close() }
        guard generation == attempt, phase == .resetting else { return }
        phase = .ended
        armCloudListener()
    }

    func send() async {
        guard phase == .connected, !sending, !draft.isEmpty, draft.utf8.count <= 2048 else { return }
        let attempt = generation
        let text = draft
        sending = true
        defer { if attempt == generation { sending = false } }
        do {
            try await transport.send(text)
            guard attempt == generation else { return }
            appendMessage(text, outgoing: true)
            if draft == text { draft = "" }
            error = nil
        } catch {
            if attempt == generation { self.error = error.localizedDescription }
        }
    }

    private func appendMessage(_ text: String, outgoing: Bool) {
        if messages.count >= 50 { messages.removeFirst() }
        messages.append(Message(text: text, outgoing: outgoing))
    }

    private func receive(_ event: TransportEvent) {
        guard phase != .idle, phase != .resetting, phase != .ended else { return }
        switch event {
        case .connecting:
            // Keep the manual Offer/Answer step visible while ICE starts.
            break
        case .connected(let route):
            let newlyConnected = phase != .connected
            if newlyConnected { GuestDiagnostics.record("connection.transport.connected") }
            self.route = route
            retryConnection = nil
            #if os(macOS)
            if let turnPeer, let offerID { turnHost.cancel(registration: turnPeer.registration, id: offerID) }
            #endif
            if let peer = peerFingerprint, let method = registeredConnectionRoute, let offerID,
               let registration = identity?.browserDataStoreIdentifier(for: peer) {
                if newlyConnected { connectedRegistration = registration }
                guard connectedRegistration == registration else { return }
                recentRoutes.connected(registration: registration, outgoing: isConnectingToPeer, id: offerID,
                    route: method, pair: route, failedLocal: connectionProgress?.fallbackFrom ?? recentRouteHint?.failedLocal,
                    supportsFullRetry: peerSupportsFullRetry,
                    endpoint: method == .signaling ? (serverDestination?.card.endpoint ?? incomingServerEndpoint) : nil)
            }
            if connectedAt == nil { connectedAt = .now }
            if newlyConnected {
                pendingTerminalReturn?.didConnect()
                pendingScreenReturn?.didConnect()
            }
            phase = .connected
            advanceConnectionProgress(to: .connected)
            if newlyConnected, signalingKeys != nil {
                transport.startDisplayNameExchange()
                if !isGuestTerminal, let peer = peerPublicKeys?.fingerprint, registeredPeerFingerprints.contains(peer) {
                    Task { [weak self] in
                        guard let self, phase == .connected, peerPublicKeys?.fingerprint == peer else { return }
                        await transport.enableFiles()
                        guard phase == .connected, peerPublicKeys?.fingerprint == peer else { return }
                        await transport.enableBrowser()
                    }
                }
            }
            #if os(macOS)
            if newlyConnected, cloudBusy || ((usesLocalSignaling || usesServerSignaling) && !isConnectingToPeer),
               let fingerprint = peerPublicKeys?.fingerprint {
                (deviceListOwner ?? self).addToDeviceList([fingerprint])
            }
            updateRemoteTerminalAuthorization()
            // WebKit also emits this event when ICE switches candidate pairs mid-session.
            if newlyConnected, let peer = registeredScreenPeer { applyReceiverScreenPolicy(for: peer, initial: true) }
            #endif
            error = nil
            if cloudBusy { finishCloudExchange(clearRecord: isConnectingToPeer) }
        case .disconnected:
            if phase == .connecting && retryFullExchange() { return }
            GuestDiagnostics.record("connection.transport.disconnected")
            if usesPushSignaling && phase == .awaitingAnswer {
                pushProgress.record(.failed(.connectionEnded), for: activePushProgressID)
                pushStatus = L("transport.connection.ended.status")
            }
            clearRegisteredScreenPermissions()
            clearManualOfferExpiry()
            clearTerminal()
            phase = .ended
            if cloudBusy { finishCloudExchange() }
            armCloudListener()
        case .message(let text):
            if phase == .connected { appendMessage(text, outgoing: false) }
        case .failed(let detail):
            if phase == .connecting && retryFullExchange() { return }
            if phase == .connecting, canRetryTURN, transport.initialICEFailed, restartExchange(turn: .request) { return }
            GuestDiagnostics.record("connection.transport.failed")
            let interrupted = phase == .connected && transport.connectionWasInterrupted
            if usesPushSignaling && phase == .awaitingAnswer {
                pushProgress.record(.failed(.connectionEnded), for: activePushProgressID)
                pushStatus = L("transport.connection.ended.status")
            }
            clearRegisteredScreenPermissions()
            clearManualOfferExpiry()
            clearTerminal()
            error = detail
            phase = .ended
            if cloudBusy { finishCloudExchange() }
            armCloudListener()
            if interrupted { onConnectionInterrupted?() }
        case .terminalReady:
            if phase == .connected {
                pendingTerminalReturn?.didConnect()
                terminalChannelReady = true
                if isConnectingToPeer {
                    #if os(macOS)
                    let live = !isGuestTerminal && onLiveTerminalAlert != nil
                    enqueue(.requestPermission(supportsLiveAlerts: live ? true : nil, notificationActions: live ? true : nil))
                    #else
                    enqueue(.requestPermission())
                    #endif
                }
                #if os(macOS)
                updateRemoteTerminalAuthorization()
                if !isConnectingToPeer { publishTerminalPermission() }
                #endif
            }
        case .terminalClosed:
            if terminalChannelReady {
                clearTerminal()
                if isConnectingToPeer { terminalState = .closed(L("terminal.connection.closed")) }
            }
            if phase == .connected && isConnectingToPeer { onTerminalChannelClosed?() }
        case .terminal(let frame):
            if phase == .connected && terminalChannelReady { receiveTerminal(frame) }
        }
    }

    func reset() async {
        guard beginReset() else { return }
        await finishReset()
    }

    private func beginReset() -> Bool {
        guard phase != .resetting else { return false }
        serverRequest?.cancel()
        serverRequest = nil
        serverDestination = nil
        incomingServerEndpoint = nil
        usingIncrementalICE = false
        reducedPath = nil
        peerSupportsFullRetry = false
        forceFullExchange = false
        retryConnection = nil
        recentRouteHint = nil
        replacingConnectionID = nil
        if registrationInvite != nil || registrationBusy { cancelKeyRegistration() }
        if usesPushSignaling && phase == .awaitingAnswer {
            GuestDiagnostics.record("push.answer.wait-cancelled")
        }
        registeredConnectionRoute = nil
        pushStatus = nil
        clearRegisteredScreenPermissions()
        generation = UUID()
        clearManualOfferExpiry()
        pauseCloudListener()
        finishCloudExchange()
        clearTerminal()
        phase = .resetting
        return true
    }

    private func finishReset() async {
        await transport.close()
        clearConnectionDetails()
        phase = .idle
        armCloudListener()
    }

    private func clearConnectionDetails() {
        incomingProtocolIssue = nil
        outbound = ""
        inbound = ""
        draft = ""
        route = ""
        messages = []
        sending = false
        offerID = nil
        awaitingBilateralAnswer = false
        isConnectingToPeer = false
        #if os(macOS)
        authenticatedIncomingTerminalPeer = nil
        incomingCloudAccount = .unrelated
        #endif
        error = nil
    }

    private enum SettingsError: LocalizedError {
        case invalidSTUN
        var errorDescription: String? { L("transport.address.lookup.invalid") }
    }

    var canOpenRemoteTerminal: Bool { phase == .connected && isConnectingToPeer }

    func recoverTerminalChannel(tab: UUID?, source: Date) async {
        guard canOpenRemoteTerminal, !isGuestTerminal, connectedAt == source, !terminalChannelReady else { return }
        preferredTerminalTabOnReconnect = tab
        pendingTerminalReturn = tab.map { _ in PeerToolReturnPermission(source: source) }
        if !(await transport.reopenTerminalChannel()), pendingTerminalReturn?.source == source {
            pendingTerminalReturn = nil
            preferredTerminalTabOnReconnect = nil
        }
    }

    func openRegisteredScreen() async throws -> GuestConnectionModel {
        guard remoteScreenAvailable, let grant = remoteScreenGrant, let peerFingerprint,
              registeredPeerFingerprints.contains(peerFingerprint) else {
            throw RegisteredScreenError.unavailable
        }
        if let registeredScreen { return registeredScreen }
        GuestDiagnostics.record("viewer.screen.request")
        let id = UUID()
        let preference = ScreenQualityPreferences.receivePreference(in: cloudPreferences)
        let screen = installRegisteredScreen(id, hosting: false, preference: preference)
        do {
            try await transport.openRegisteredScreen(id, hosting: false, grant: grant, preference: preference)
            guard registeredScreen === screen, remoteScreenGrant == grant else { throw RegisteredScreenError.unavailable }
            screen.followVideoQualitySettings()
            return screen
        } catch {
            closeRegisteredScreen(screen)
            throw error
        }
    }

    func closeRegisteredScreen(_ screen: GuestConnectionModel) {
        guard registeredScreen === screen else { return }
        #if os(iOS)
        screen.endScreenPresentation()
        #endif
        screen.stop()
    }

    private enum RegisteredScreenError: LocalizedError {
        case unavailable
        var errorDescription: String? { L("terminal.remote.screen.start.failed") }
    }

    private func installRegisteredScreen(_ id: UUID, hosting: Bool, preference: ScreenVideoPreference) -> GuestConnectionModel {
        transport.registeredScreenID = id
        let screen = GuestConnectionModel(registeredSession: self, id: id, isHost: hosting, preference: preference,
                                          qualityPreferences: cloudPreferences) { [weak self] in
            guard let self, self.registeredScreen?.registeredScreenID == id else { return }
            #if os(macOS)
            let failure = self.registeredScreen?.registeredCaptureFailure
            #endif
            self.registeredScreen = nil
            self.transport.registeredScreenID = nil
            Task { [transport = self.transport] in await transport.closeRegisteredScreen(id) }
            #if os(macOS)
            if hosting, let failure, self.localScreenGrant != nil {
                if let peer = self.registeredScreenPeer {
                    let services = self.receiverServices(for: peer)
                    if services.screenEnabled && services.screenDisplayID != self.registeredScreenDisplayID {
                        self.applyReceiverScreenPolicy(for: peer)
                        return
                    }
                }
                self.withdrawReceiverScreenGrant()
                self.registeredScreenError = failure
            }
            #endif
        }
        registeredScreen = screen
        return screen
    }

    private func receiveScreenRequest(_ id: UUID, grant: UUID, preference: ScreenVideoPreference) {
        #if os(macOS)
        GuestDiagnostics.record("host.screen.request")
        if displayObserver != nil, let peer = registeredScreenPeer {
            applyReceiverScreenPolicy(for: peer)
        }
        if registeredScreenPeer != nil, registeredScreen == nil, localScreenGrant == grant,
           let display = registeredScreenDisplayID, let startRegisteredCapture {
            let screen = installRegisteredScreen(id, hosting: true, preference: preference)
            if let peer = registeredScreenPeer {
                screen.setRegisteredControlPolicy(receiverServices(for: peer).screenControlAllowed)
            }
            Task {
                do {
                    guard registeredScreen === screen, localScreenGrant == grant else { return }
                    try await transport.openRegisteredScreen(id, hosting: true, grant: grant)
                    guard registeredScreen === screen, localScreenGrant == grant else { return }
                    await startRegisteredCapture(screen, display)
                } catch {
                    closeRegisteredScreen(screen)
                }
            }
            return
        }
        #endif
        Task { await transport.closeRegisteredScreen(id) }
    }

    private func clearRegisteredScreenPermissions() {
        pendingScreenReturn = nil
        if authorizedScreenReturn != nil { authorizedScreenReturn = nil }
        remoteScreenGrant = nil
        #if os(iOS)
        screenThumbnail.clear()
        #endif
        #if os(macOS)
        localScreenGrant = nil
        registeredScreenDisplayID = nil
        registeredScreenError = nil
        displayObserver = nil
        pendingDisplayCheck = nil
        startRegisteredCapture = nil
        #endif
        registeredScreen?.stop()
    }

    #if os(macOS)
    var registeredScreenPeer: String? {
        guard !isGuestTerminal, role == .mac, phase == .connected, !isConnectingToPeer, incomingCloudAccount != .revoked,
              let peer = authenticatedIncomingTerminalPeer, registeredPeerFingerprints.contains(peer) else { return nil }
        return peer
    }

    /// Whether files that reach this Mac from the device on the other end, whichever side connected,
    /// get Gatekeeper's check. A guest, or a device that is not registered, always does.
    var checksPeerFilesWithGatekeeper: Bool {
        guard !isGuestTerminal, let peer = isConnectingToPeer ? peerPublicKeys?.fingerprint : registeredScreenPeer,
              let registration = (deviceListOwner ?? self).mcpRegistration(for: peer) else { return true }
        return GatekeeperCheck.enabled(for: registration, in: cloudPreferences)
    }

    func receiverServices(for fingerprint: String) -> ReceiverServices {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            return deviceListOwner.receiverServices(for: fingerprint)
        }
        guard let device = terminalPerson(for: fingerprint)?.devices.first(where: { $0.id == fingerprint }) else {
            return ReceiverServices()
        }
        let inherited = device.groupTerminalAllowed == true
        return ReceiverServices(terminalEnabled: device.terminalEnabled ?? inherited,
                                terminalInputAllowed: device.terminalInputAllowed ?? inherited,
                                terminalImagePasteAllowed: device.terminalImagePasteAllowed == true,
                                screenEnabled: device.screenDisplayUUID != nil,
                                screenDisplayID: device.screenDisplayUUID.flatMap(resolveReceiverScreenDisplay),
                                screenControlAllowed: device.screenControlAllowed == true)
    }

    func setReceiverTerminalEnabled(_ enabled: Bool, for fingerprint: String) {
        updateReceiverDevice(fingerprint) { $0.terminalEnabled = enabled }
    }

    func setReceiverTerminalPermissions(enabled: Bool, allowsInput: Bool, for fingerprint: String) {
        updateReceiverDevice(fingerprint) { device in
            device.terminalEnabled = enabled
            device.terminalInputAllowed = enabled && allowsInput
        }
    }

    func setReceiverTerminalInputAllowed(_ allowed: Bool, for fingerprint: String) {
        updateReceiverDevice(fingerprint) { $0.terminalInputAllowed = allowed }
    }

    func setReceiverTerminalImagePasteAllowed(_ allowed: Bool, for fingerprint: String) {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            deviceListOwner.setReceiverTerminalImagePasteAllowed(allowed, for: fingerprint)
            return
        }
        updateReceiverDevice(fingerprint) { $0.terminalImagePasteAllowed = allowed }
    }

    func setReceiverScreenDisplay(_ display: CGDirectDisplayID?, for fingerprint: String) {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            deviceListOwner.setReceiverScreenDisplay(display, for: fingerprint)
            return
        }
        var uuid: String?
        if let display {
            guard GuestScreenCapture.displayOptions().contains(where: { $0.id == display }),
                  let identity = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return }
            uuid = CFUUIDCreateString(nil, identity) as String
        }
        updateReceiverDevice(fingerprint) {
            $0.screenDisplayUUID = uuid
            if uuid == nil { $0.screenControlAllowed = false }
        }
        applyReceiverScreenPolicy(for: fingerprint)
    }

    func setReceiverScreenControlAllowed(_ allowed: Bool, for fingerprint: String) {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            deviceListOwner.setReceiverScreenControlAllowed(allowed, for: fingerprint)
            return
        }
        updateReceiverDevice(fingerprint) { device in
            device.screenControlAllowed = allowed && device.screenDisplayUUID != nil
        }
        applyReceiverScreenPolicy(for: fingerprint)
    }

    @discardableResult
    func updateReceiverDevice(_ fingerprint: String, change: (inout TerminalPerson.Device) -> Void) -> Bool {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            return deviceListOwner.updateReceiverDevice(fingerprint, change: change)
        }
        var found = false
        let saved = updateTerminalPeople { people in
            guard let person = people.firstIndex(where: { $0.devices.contains { $0.id == fingerprint } }),
                  let device = people[person].devices.firstIndex(where: { $0.id == fingerprint }) else { return }
            change(&people[person].devices[device])
            found = true
        }
        return saved && found
    }

    private func applyReceiverScreenPolicy(for fingerprint: String, initial: Bool = false) {
        if let session = incomingRegisteredSession(for: fingerprint) {
            session.applyReceiverScreenPolicy(for: fingerprint, initial: initial)
        }
        guard registeredScreenPeer == fingerprint else { return }
        let services = receiverServices(for: fingerprint)
        let publishDenial = !services.screenEnabled && (initial || displayObserver != nil)
        if !services.screenEnabled {
            displayObserver = nil
        } else if displayObserver == nil {
            let workspace = NSWorkspace.shared.notificationCenter
            displayObserver = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .merge(with: workspace.publisher(for: NSWorkspace.screensDidWakeNotification),
                       workspace.publisher(for: NSWorkspace.didWakeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.applyReceiverScreenPolicy(for: fingerprint) }
        }
        // Quartz may publish the display *after* the last wake or topology notification.
        if !services.screenEnabled || services.screenDisplayID != nil {
            pendingDisplayCheck = nil
        } else if pendingDisplayCheck == nil {
            pendingDisplayCheck = Timer.publish(every: 5, tolerance: 1, on: .main, in: .common).autoconnect()
                .sink { [weak self] _ in self?.applyReceiverScreenPolicy(for: fingerprint) }
        }
        setRegisteredScreenDisplay(services.screenDisplayID, publishDenial: publishDenial)
        if !services.screenEnabled { registeredScreenError = nil }
        registeredScreen?.setRegisteredControlPolicy(services.screenControlAllowed)
    }

    private func withdrawReceiverScreenGrant() {
        if registeredScreenPeer != nil {
            // Capture or transport failure ends this grant. The saved display and input policy survive it.
            setRegisteredScreenDisplay(nil)
        } else {
            clearRegisteredScreenPermissions()
        }
    }

    func setRegisteredScreenDisplay(_ displayID: CGDirectDisplayID?, publishDenial: Bool = false, startCapture: @escaping @MainActor
        (GuestConnectionModel, CGDirectDisplayID) async -> Void = { screen, display in await screen.startSharing(displayID: display) }) {
        guard registeredScreenPeer != nil, registeredScreenDisplayID != displayID || publishDenial else { return }
        let grant = displayID.map { _ in UUID() }
        let current = generation
        localScreenGrant = grant
        registeredScreenDisplayID = displayID
        startRegisteredCapture = displayID == nil ? nil : startCapture
        registeredScreenError = nil
        registeredScreen?.stop()
        Task {
            guard generation == current, localScreenGrant == grant else { return }
            do { try await transport.setRegisteredScreenGrant(grant) }
            catch {
                guard generation == current, localScreenGrant == grant else { return }
                if grant != nil { withdrawReceiverScreenGrant() }
                registeredScreenError = error.localizedDescription
            }
        }
    }
    #endif

    var creatingRemoteTerminalTab: Bool { tabCreationRequest != nil }
    func canCloseRemoteTerminalTab(_ tabID: UUID) -> Bool {
        canOpenRemoteTerminal && terminalChannelReady && remoteTerminalRequested && remoteTerminalAllowed &&
            remoteTerminalInputAllowed && !tabsAwaitingClosure.contains(tabID) && remoteTerminalTabs.contains { $0.id == tabID }
    }

    func closeRemoteTerminalTab(_ tabID: UUID) {
        guard canCloseRemoteTerminalTab(tabID) else { return }
        tabsAwaitingClosure.insert(tabID)
        remoteTabClosureError = nil
        enqueue(.closeTab(tabID: tabID))
    }

    var canCreateRemoteTerminalTab: Bool {
        canOpenRemoteTerminal && terminalChannelReady && remoteTerminalRequested && remoteTerminalTabsAvailable &&
            remoteTerminalInputAllowed && remoteAllowsTabCreation && !creatingRemoteTerminalTab &&
            remoteTerminalTabs.count < TerminalTabInfo.maximumOpenTabs
    }

    func createRemoteTerminalTab() { requestTerminalTab(destination: .primary) }

    func createRemoteTerminalTab(onCreated: @escaping (UUID) -> Void) {
        requestTerminalTab(destination: .workspace(onCreated))
    }

    func createSecondaryTerminalTab() {
        guard remoteTerminalSplitSupported, primaryTerminal.tabID != nil else { return }
        requestTerminalTab(destination: .secondary)
    }

    private func requestTerminalTab(destination: TabCreationDestination) {
        guard canCreateRemoteTerminalTab else { return }
        let requestID = UUID()
        tabCreationRequest = requestID
        createdTabDestination = destination
        remoteTabCreationError = nil
        enqueue(.createTab(requestID: requestID))
        tabCreationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.tabCreationRequest == requestID else { return }
            self.finishTabCreation(error: L("terminal.tab.create.timeout"))
        }
    }

    private func finishTabCreation(error: String? = nil) {
        tabCreationTimeout?.cancel()
        tabCreationTimeout = nil
        if let id = tabCreationRequest, let index = outbox.firstIndex(of: .createTab(requestID: id)) {
            queuedBytes -= frameCost(outbox.remove(at: index))
        }
        tabCreationRequest = nil
        createdTabDestination = nil
        remoteTabCreationError = error
    }

    func requestWorkspaceCatalogIfNeeded() {
        if !remoteTerminalRequested || (!remoteTerminalTabsAvailable && terminalState != .opening) {
            openTerminal(columns: 80, rows: 24)
        }
    }

    func openTerminal(columns: Int, rows: Int) {
        guard canOpenRemoteTerminal, terminalChannelReady, primaryTerminal.id == nil,
              !isGuestTerminal || guestTerminalAllowed,
              (1...500).contains(columns), (1...300).contains(rows) else { return }
        remoteTerminalRequested = true
        primaryTerminal.resize(columns: columns, rows: rows)
        if remoteTerminalTabsAvailable && !remoteTerminalTabs.isEmpty {
            openPreferredRemoteTerminalTab()
            return
        }
        remoteTerminalTabsAvailable = false
        terminalState = .opening
        // A normal first visit can start a shell. Returning to a specific tab
        // must never create a replacement when that tab has gone away.
        if preferredTerminalTabOnReconnect != nil && supportsExistingTabLookup {
            enqueue(.requestAlertTabs)
        } else {
            enqueue(.requestTabs)
        }
        openTimeout?.cancel()
        openTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.remoteTerminalRequested,
                  !self.remoteTerminalTabsAvailable else { return }
            self.terminalState = .closed(L("terminal.remote.tab.list.failed"))
        }
    }

    private func makeTerminalAttachment() -> RemoteTerminalAttachment {
        RemoteTerminalAttachment(session: self) { [weak self] frame in self?.enqueue(frame) }
    }

    func terminalAttachment(for display: TerminalDisplay) -> RemoteTerminalAttachment? {
        terminalAttachments.first { $0.display === display }
    }

    func terminalAttachment(forRevision revision: UUID) -> RemoteTerminalAttachment? {
        terminalAttachments.first { $0.display.revision == revision }
    }

    func selectRemoteTerminalTab(_ id: UUID, userInitiated: Bool = true) {
        guard canOpenRemoteTerminal, terminalChannelReady, secondaryTerminal?.tabID != id,
              !windowTerminals.contains(where: { $0.tabID == id }),
              remoteTerminalTabs.contains(where: { $0.id == id }) else { return }
        if userInitiated, case .primary = createdTabDestination { createdTabDestination = nil }
        preferredTerminalTabOnReconnect = nil
        remoteTerminalRequested = true
        openTimeout?.cancel()
        primaryTerminal.open(id)
    }

    func openSecondaryTerminal(tabID: UUID) {
        guard remoteTerminalSplitSupported, canOpenRemoteTerminal, remoteTerminalRequested, terminalChannelReady,
              remoteTerminalAllowed, let primaryTab = primaryTerminal.tabID, primaryTab != tabID,
              remoteTerminalTabs.contains(where: { $0.id == tabID }) else { return }
        if case .secondary = createdTabDestination { createdTabDestination = nil }
        let attachment = secondaryTerminal ?? makeTerminalAttachment()
        attachment.open(tabID)
        if secondaryTerminal == nil { secondaryTerminal = attachment }
    }

    func closeSecondaryTerminal() {
        if case .secondary = createdTabDestination { createdTabDestination = nil }
        guard let secondary = secondaryTerminal else { return }
        secondary.clear(sendClose: terminalChannelReady)
        secondaryTerminal = nil
    }

    func selectAdjacentRemoteTerminalTab(forward: Bool) {
        selectAdjacentRemoteTerminalTab(forward: forward, in: primaryTerminal)
    }

    func selectAdjacentRemoteTerminalTab(forward: Bool, in attachment: RemoteTerminalAttachment) {
        guard attachment === primaryTerminal || attachment === secondaryTerminal else { return }
        let primary = attachment === primaryTerminal
        let otherTab = primary ? secondaryTerminal?.tabID : primaryTerminal.tabID
        let available = remoteTerminalTabs.filter { $0.id != otherTab }
        guard let index = available.firstIndex(where: { $0.id == attachment.tabID }) else { return }
        let adjacent = index + (forward ? 1 : -1)
        guard available.indices.contains(adjacent) else { return }
        if primary { selectRemoteTerminalTab(available[adjacent].id) }
        else { openSecondaryTerminal(tabID: available[adjacent].id) }
    }

    func sendTerminalInput(_ bytes: Data) {
        sendTerminalInput(bytes, to: primaryTerminal)
    }

    func sendTerminalInput(_ bytes: Data, to attachment: RemoteTerminalAttachment) {
        guard terminalAttachments.contains(where: { $0 === attachment }),
              attachment.state == .active, remoteTerminalInputAllowed, let id = attachment.id else { return }
        enqueueBytes(bytes, id: id, outgoingFromHost: false)
    }

    #if os(iOS)
    func sendTerminalCredential(_ text: String, into revision: UUID) -> Bool {
        guard let attachment = terminalAttachment(forRevision: revision), terminalChannelReady,
              attachment.state == .active, remoteTerminalInputAllowed, attachment.id != nil,
              PasswordInputEditor.accepts(text) else { return false }
        var input = Data(text.utf8)
        input.append(0x0D)
        sendTerminalInput(input, to: attachment)
        return terminalChannelReady
    }
    #endif

    func resizeTerminal(columns: Int, rows: Int, stableColumns: Int? = nil, stableRows: Int? = nil) {
        primaryTerminal.resize(columns: columns, rows: rows, stableColumns: stableColumns, stableRows: stableRows)
    }

    func fitTerminalToThisDevice() { primaryTerminal.fitToThisDevice() }

    #if os(iOS)
    /// Two presentations can briefly overlap while the live renderer changes
    /// owners. Only the last one leaving should stop the detail subscription.
    func setTerminalTabDetailsVisible(_ visible: Bool, owner: UUID) {
        let wasActive = !terminalDetailViewers.isEmpty
        if visible && !isGuestTerminal && canOpenRemoteTerminal && terminalChannelReady && remoteTerminalAllowed {
            terminalDetailViewers.insert(owner)
        } else {
            terminalDetailViewers.remove(owner)
        }
        let active = !terminalDetailViewers.isEmpty
        guard active != wasActive else { return }
        if !active { remoteTerminalTabDetails = [:] }
        enqueue(.requestPermission(wantsTabDetails: active))
    }
    #endif

    func closeTerminal() {
        guard remoteTerminalRequested else { return }
        #if os(iOS)
        if !terminalDetailViewers.isEmpty {
            terminalDetailViewers.removeAll()
            remoteTerminalTabDetails = [:]
            enqueue(.requestPermission(wantsTabDetails: false))
        }
        terminalKeyboardLayout.reset()
        #endif
        finishTabCreation()
        tabsAwaitingClosure.removeAll()
        remoteTabClosureError = nil
        remoteTerminalRequested = false
        openTimeout?.cancel()
        openTimeout = nil
        clearWindowTerminals(sendClose: terminalChannelReady)
        closeSecondaryTerminal()
        primaryTerminal.detach()
        terminalState = .closed(L("control.remote.ended"))
    }

    private func openPreferredRemoteTerminalTab(fallbackIndex: Int = 0) {
        if let preferredTerminalTabOnReconnect, !workspaceManagesTerminalSelection,
           !remoteTerminalTabs.contains(where: { $0.id == preferredTerminalTabOnReconnect }) {
            // A different shell could receive a command intended for the missing one.
            // Keep any surviving split pane and wait for an explicit selection.
            terminalState = .closed(L("terminal.remote.tab.ended"))
            return
        }
        if remoteTerminalTabs.count == 1, remoteTerminalTabs.first?.id == secondaryTerminal?.tabID {
            closeSecondaryTerminal()
        }
        let occupied = Set((windowTerminals + [secondaryTerminal].compactMap { $0 }).compactMap(\.tabID))
        let available = remoteTerminalTabs.filter { !occupied.contains($0.id) }
        let restored = available.first { $0.id == preferredTerminalTabOnReconnect }
        preferredTerminalTabOnReconnect = nil
        if !available.isEmpty {
            let selected = available.first { $0.id == selectedRemoteTerminalTabID }
            let id = selected?.id ?? restored?.id ?? available[min(fallbackIndex, available.count - 1)].id
            selectRemoteTerminalTab(id, userInitiated: false)
        } else {
            terminalState = .closed(remoteTerminalAllowed ? L("terminal.mac.sessions.empty") :
                                    L("terminal.shared.sessions.unavailable"))
        }
    }

    private func receiveRemoteTerminalTabs(_ tabs: [TerminalTabInfo], more: Bool, allowsCreation: Bool) {
        guard pendingRemoteTerminalTabs.count + tabs.count <= Self.maxCatalogTabs else {
            failTerminal(L("terminal.remote.tab.list.too.large"))
            return
        }
        for tab in tabs {
            guard pendingRemoteTerminalTabIDs.insert(tab.id).inserted else {
                failTerminal(L("terminal.remote.tab.list.invalid"))
                return
            }
        }
        pendingRemoteTerminalTabs.append(contentsOf: tabs)
        guard !more else { return }
        let catalog = pendingRemoteTerminalTabs
        guard Set(catalog.map(\.number)).count == catalog.count else {
            failTerminal(L("terminal.remote.tab.list.invalid"))
            return
        }
        let ids = pendingRemoteTerminalTabIDs
        pendingRemoteTerminalTabs.removeAll(keepingCapacity: true)
        pendingRemoteTerminalTabIDs.removeAll(keepingCapacity: true)
        let isInitialCatalog = !remoteTerminalTabsAvailable
        let previousIndex = remoteTerminalTabs.firstIndex { $0.id == selectedRemoteTerminalTabID }
        if let selected = selectedRemoteTerminalTabID, !ids.contains(selected), !tabsAwaitingClosure.contains(selected),
           preserveTerminalSelection?(selected) == true {
            preferredTerminalTabOnReconnect = selected
        }
        #if os(iOS)
        if !remoteTerminalTabDetails.keys.allSatisfy(ids.contains) {
            remoteTerminalTabDetails = remoteTerminalTabDetails.filter { ids.contains($0.key) }
        }
        #endif
        viewedTerminalCompletions.reconcile(with: catalog)
        remoteTerminalTabs = catalog
        if !tabsAwaitingClosure.isEmpty { tabsAwaitingClosure.formIntersection(ids) }
        remoteAllowsTabCreation = allowsCreation
        remoteTerminalTabsAvailable = true
        for attachment in windowTerminals where attachment.tabID.map({ !ids.contains($0) }) == true {
            attachment.clear(sendClose: true)
        }
        if let id = secondaryTerminal?.tabID, !ids.contains(id) { closeSecondaryTerminal() }
        if let id = selectedRemoteTerminalTabID, !ids.contains(id) { primaryTerminal.clear(sendClose: true) }
        if remoteTerminalRequested && (isInitialCatalog || (!workspaceManagesTerminalSelection && selectedRemoteTerminalTabID == nil)) {
            GuestDiagnostics.record("viewer.terminal.catalog")
            openTimeout?.cancel()
            openTimeout = nil
            openPreferredRemoteTerminalTab(fallbackIndex: previousIndex ?? 0)
        }
    }

    private func receiveTerminal(_ frame: TerminalFrame) {
        if isConnectingToPeer, terminalAttachments.contains(where: { $0.receive(frame) }) {
            if case .ended(_, TerminalFrame.displayTimeout) = frame { onTerminalDisplayTimeout?() }
            return
        }
        switch (isConnectingToPeer, frame) {
        case let (_, .pushSetup(challenge, request, sealed)):
            receiveConnectedPushSetup(challenge: challenge, request: request, sealed: sealed)
        case let (true, .permission(allowed, allowsInput, supportsSplit, maximumAttachments, supportsAlerts, displayResume, challenge)):
            if pushChallenge != challenge {
                pushChallenge = challenge
                pushRequest = nil
                requestConnectedPushSetup()
            }
            supportsDisplayResume = allowed && !isGuestTerminal && displayResume == true
            supportsExistingTabLookup = supportsDisplayResume || (allowed && !isGuestTerminal && supportsAlerts == true)
            remoteAttachmentLimit = allowed ? min(TerminalTabInfo.maximumOpenTabs, max(1, maximumAttachments ?? (supportsSplit == true ? 2 : 1))) : 1
            let canSplit = allowed && supportsSplit == true
            if remoteTerminalSplitSupported != canSplit {
                remoteTerminalSplitSupported = canSplit
                if !canSplit { closeSecondaryTerminal() }
            }
            if let pending = pendingTerminalReturn {
                pendingTerminalReturn = nil
                if allowed, pending.isCurrent { authorizedTerminalReturn = pending }
            }
            if !allowed {
                if authorizedTerminalReturn != nil { authorizedTerminalReturn = nil }
                if !isGuestTerminal { onViewerToolDenied?(.terminal) }
            }
            if remoteTerminalAllowed != allowed { remoteTerminalAllowed = allowed }
            #if os(iOS)
            if !allowed {
                terminalDetailViewers.removeAll()
                if !remoteTerminalTabDetails.isEmpty { remoteTerminalTabDetails = [:] }
            }
            receivedTerminalPermission = true
            let supports = !isGuestTerminal && supportsAlerts == true
            if supportsTerminalAlerts != supports {
                supportsTerminalAlerts = supports
                if supports { refreshTerminalAlerts() }
                else { resetTerminalAlerts() }
            }
            #endif
            let writable = allowed && (allowsInput ?? true)
            if remoteTerminalInputAllowed != writable { remoteTerminalInputAllowed = writable }
            if isGuestTerminal, !allowed, remoteTerminalRequested {
                closeTerminal()
            } else if !writable, creatingRemoteTerminalTab {
                finishTabCreation(error: L("terminal.input.disabled"))
            }
        case let (true, .tabs(tabs, more, allowsCreation)):
            receiveRemoteTerminalTabs(tabs, more: more, allowsCreation: allowsCreation)
        case let (true, .tabCloseRejected(tabID)):
            if tabsAwaitingClosure.remove(tabID) != nil {
                remoteTabClosureError = L("terminal.tab.close.permission.error")
            }
        case let (true, .tabCreated(requestID, tabID)) where tabCreationRequest == requestID:
            guard let tabID, remoteTerminalTabs.contains(where: { $0.id == tabID }) else {
                finishTabCreation(error: L("terminal.tab.create.failed"))
                return
            }
            let destination = createdTabDestination
            finishTabCreation()
            switch destination {
            case .primary: selectRemoteTerminalTab(tabID, userInitiated: false)
            case .secondary: openSecondaryTerminal(tabID: tabID)
            case .workspace(let onCreated): onCreated(tabID)
            case nil: break
            }
        #if os(iOS)
        case let (true, .tabDetails(id, details)):
            guard !terminalDetailViewers.isEmpty, !isGuestTerminal, remoteTerminalAllowed,
                  details.isValid, remoteTerminalTabs.contains(where: { $0.id == id }),
                  remoteTerminalTabDetails[id] != details else { return }
            remoteTerminalTabDetails[id] = details
        case let (true, .alertResult(id, accepted)):
            finishAlertUpdate(id: id, accepted: accepted)
        #elseif os(macOS)
        case (false, .requestAlertTabs) where !isGuestTerminal && allowRemoteTerminal:
            // A notification or return to a closed tab must never create a new shell.
            remoteRequestedTerminalTabs = true
            publishLocalTerminalTabs(force: true)
        case let (false, .alertSubscription(id, proof)):
            let accepted = saveTerminalSubscription(proof)
            enqueue(.alertResult(id: id, accepted: accepted))
        case let (false, .requestPermission(live, actions, wantsDetails)):
            if let wantsDetails {
                // Never opt in via an alert lookup, a legacy viewer or a guest.
                viewerWantsTabDetails = wantsDetails && allowRemoteTerminal && registeredScreenPeer != nil
                updateTabDetailSubscriptions()
                return
            }
            acceptsLiveTerminalAlerts = !isGuestTerminal && live == true
            acceptsNotificationActions = acceptsLiveTerminalAlerts && actions == true
            publishTerminalPermission()
        case let (true, .liveAlert(notice)):
            guard notice.isValid, (notice.action == nil ? canReceiveLiveTerminalAlert : canReceiveLiveNotice) else { return }
            let now = ContinuousClock.now
            liveAlertHistory.removeAll { now - $0.date >= .seconds(60) }
            guard liveAlertHistory.count < 24, !liveAlertHistory.contains(where: { $0.id == notice.id }) else { return }
            liveAlertHistory.append((notice.id, now))
            onLiveTerminalAlert?(notice)
        case (false, .requestTabs):
            GuestDiagnostics.record("host.terminal.catalog-request")
            remoteRequestedTerminalTabs = false
            prepareLocalTerminalForPeerIfNeeded()
            remoteRequestedTerminalTabs = true
            publishLocalTerminalTabs(force: true)
        case let (false, .createTab(requestID)):
            createLocalTabForPeer(requestID: requestID)
        case let (false, .closeTab(tabID)):
            guard canManageLocalTerminalTabs,
                  localTerminals.contains(where: { $0.id == tabID && $0.state == .active }),
                  let onCloseLocalTerminal else {
                enqueue(.tabCloseRejected(tabID: tabID))
                return
            }
            onCloseLocalTerminal(tabID)
        case let (false, .openTab(id, tabID, columns, rows, supportsSharedSize, supportsOutputFlow)):
            GuestDiagnostics.record("host.terminal.attach-request")
            attachLocalTerminalPeer(id: id, tabID: tabID, columns: columns, rows: rows,
                                    supportsSharedSize: supportsSharedSize == true, supportsOutputFlow: supportsOutputFlow == true)
        case let (false, .outputConsumed(id, bytes)):
            if let stream = hostedTerminals[id], stream.usesOutputFlow, bytes > 0, bytes <= stream.unconsumedOutput {
                stream.unconsumedOutput -= bytes
            }
        case let (false, .suspendOutput(id)) where !isGuestTerminal && allowRemoteTerminal:
            guard let stream = hostedTerminals[id], stream.usesOutputFlow, stream.ready else { return }
            GuestDiagnostics.record("host.terminal.suspended")
            stream.suspended = true
            stream.ready = false
            // Only a fully acknowledged, unchanged renderer can be reused.
            stream.needsSnapshot = stream.unconsumedOutput != 0 || stream.queuedFrames != 0
            discardPendingOutput(for: stream)
            updateTerminalSenderPressure(stream)
        case let (false, .resumeOutput(id, newID)) where !isGuestTerminal:
            resumeLocalTerminalPeer(id, as: newID)
        case let (false, .input(id, bytes)) where allowRemoteTerminalInput:
            if let stream = hostedTerminals[id], stream.ready {
                stream.terminal.sendInput(bytes, from: stream.attachmentID)
            }
        case let (false, .resize(id, columns, rows)) where allowRemoteTerminalInput:
            if let stream = hostedTerminals[id], stream.ready {
                stream.terminal.resizeForPeer(id: stream.attachmentID, columns: columns, rows: rows)
            }
        case let (false, .takeSizeControl(id, columns, rows)) where allowRemoteTerminalInput:
            if let stream = hostedTerminals[id], stream.ready {
                stream.terminal.claimResize(id: stream.attachmentID, columns: columns, rows: rows)
            }
        case let (false, .close(id)):
            detachLocalTerminalPeer(id)
        #endif
        default: break
        }
    }

    #if os(macOS)
    var canShareLocalTerminal: Bool { role == .mac && !isConnectingToPeer && (isGuestTerminal || peerFingerprint != nil) }

    private var canManageLocalTerminalTabs: Bool {
        phase == .connected && terminalChannelReady && canShareLocalTerminal &&
            allowRemoteTerminalInput && remoteRequestedTerminalTabs
    }

    func setGuestTerminalAllowed(_ allowed: Bool, acceptsInput: Bool) {
        let writable = allowed && acceptsInput
        guard isGuestTerminal, !isConnectingToPeer, phase == .connected, terminalChannelReady,
              guestTerminalConsent != allowed || guestTerminalInputConsent != writable else { return }
        let wasAllowed = guestTerminalConsent
        guestTerminalConsent = allowed
        guestTerminalInputConsent = writable
        updateRemoteTerminalAuthorization()
        if wasAllowed && !allowed { onEndGuestTerminals?() }
    }

    func setGuestTerminalInputAllowed(_ allowed: Bool) {
        guard guestTerminalAllowed else { return }
        setGuestTerminalAllowed(true, acceptsInput: allowed)
    }

    private func createLocalTabForPeer(requestID: UUID) {
        var tabID: UUID?
        if canManageLocalTerminalTabs {
            if let created = createdTabsByRequest[requestID] {
                tabID = localTerminals.first { $0.id == created && $0.state == .active }?.id
            } else if workspaceHasCapacity && createdTabsByRequest.count < Self.maxCatalogTabs,
                      let created = onCreateLocalTerminal?() {
                // setLocalTerminals publishes the updated catalog on the ordered channel before this reply.
                createdTabsByRequest[requestID] = created
                tabID = created
            }
        }
        enqueue(.tabCreated(requestID: requestID, tabID: tabID))
    }

    private func prepareLocalTerminalForPeerIfNeeded() {
        guard workspaceHasCapacity, canShareLocalTerminal, allowRemoteTerminalInput || (isGuestTerminal && allowRemoteTerminal),
              !localTerminals.contains(where: { $0.state == .active }) else { return }
        onPrepareLocalTerminal?()
    }

    func setLocalTerminals(_ terminals: [LocalTerminalSession], workspaceHasCapacity: Bool = true) {
        let hasRoom = workspaceHasCapacity && terminals.count < TerminalTabInfo.maximumOpenTabs
        let capacityChanged = self.workspaceHasCapacity != hasRoom
        self.workspaceHasCapacity = hasRoom
        let ids = Set(terminals.map(\.id))
        if incomingPeerFingerprint == nil {
            for terminal in localTerminals where !ids.contains(terminal.id) {
                terminal.onStateChange = nil
                terminal.onTitleChange = nil
                terminal.onProgramEvent = nil
                terminal.onNotificationsDisabled = nil
                terminalAlertSender.cancel(tab: terminal.id)
            }
            for terminal in terminals {
                let id = terminal.id
                terminal.onStateChange = { [weak self] state in
                    self?.localTerminalChanged(id: id, state: state)
                }
                terminal.onTitleChange = { [weak self] in self?.scheduleTerminalCatalog() }
                terminal.onNotificationsDisabled = { [weak self] in self?.terminalAlertSender.cancel(tab: id) }
                terminal.onProgramEvent = { [weak self] status in
                    self?.scheduleTerminalAlert(for: id, status: status)
                }
            }
        }
        localTerminals = terminals
        for (id, stream) in hostedTerminals where !ids.contains(stream.terminal.id) {
            endLocalTerminalAttachment(id, reason: "terminal.remote.closed")
        }
        publishLocalTerminalTabs(force: capacityChanged)
        for session in incomingRegisteredSessions {
            session.setLocalTerminals(terminals, workspaceHasCapacity: hasRoom)
        }
    }

    func setRemoteTerminalAllowed(_ allowed: Bool) {
        guard let peerFingerprint else { return }
        updateTerminalPeople { people in
            guard let index = people.firstIndex(where: { $0.devices.contains { $0.id == peerFingerprint } }) else { return }
            people[index].setTerminalAllowed(allowed)
        }
    }

    func setTerminalAllowed(_ allowed: Bool, for personID: UUID) {
        updateTerminalPeople { people in
            guard let person = people.firstIndex(where: { $0.id == personID }) else { return }
            people[person].setTerminalAllowed(allowed)
        }
    }

    func renameTerminalPerson(_ id: UUID, to name: String) {
        guard let name = TerminalPerson.normalizedName(name) else { return }
        updateTerminalPeople { people in
            guard let person = people.firstIndex(where: { $0.id == id }) else { return }
            people[person].customName = name
        }
    }

    func moveTerminalDevice(_ fingerprint: String, to personID: UUID?) {
        updateTerminalPeople { people in
            guard let source = people.firstIndex(where: { $0.devices.contains { $0.id == fingerprint } }),
                  let member = people[source].devices.firstIndex(where: { $0.id == fingerprint }) else { return }
            if let personID {
                guard let destination = people.firstIndex(where: { $0.id == personID }),
                      destination != source else { return }
                var device = people[source].devices.remove(at: member)
                device.manuallyAssigned = true
                people[destination].devices.append(device)
            } else {
                guard people[source].devices.count > 1 else { return }
                var device = people[source].devices.remove(at: member)
                device.manuallyAssigned = true
                people.append(TerminalPerson(device: device))
            }
            if people[source].devices.isEmpty { people.remove(at: source) }
            confirmedOwnTerminalDevices.removeValue(forKey: fingerprint)
        }
    }

    func rememberTerminalDeviceName(_ name: String, for fingerprint: String) {
        guard identity?.registeredPeerFingerprints.contains(fingerprint) == true,
              let name = TerminalPerson.normalizedName(name) else { return }
        updateTerminalPeople { people in
            guard let person = people.firstIndex(where: { $0.devices.contains { $0.id == fingerprint } }),
                  let device = people[person].devices.firstIndex(where: { $0.id == fingerprint }) else { return }
            people[person].devices[device].name = name
        }
    }

    func markTerminalDeviceAsSameAccount(_ fingerprint: String) {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            deviceListOwner.markTerminalDeviceAsSameAccount(fingerprint)
            return
        }
        guard role == .mac, let registration = identity?.browserDataStoreIdentifier(for: fingerprint),
              confirmedOwnTerminalDevices[fingerprint] != registration else { return }
        confirmedOwnTerminalDevices[fingerprint] = registration
        updateTerminalPeople { people in
            TerminalPeopleStore.groupSameAccountDevice(fingerprint, confirmed: Set(confirmedOwnTerminalDevices.keys), in: &people)
        }
    }

    private func revokeTerminalAccountProof() {
        if incomingCloudAccount == .bound || incomingCloudAccount == .checking {
            displayObserver = nil
            pendingDisplayCheck = nil
            if registeredScreenDisplayID != nil { setRegisteredScreenDisplay(nil) }
            incomingCloudAccount = .revoked
            files.hostAuthorizationRevoked()
            browser.refreshPermission()
        }
        confirmedOwnTerminalDevices.removeAll()
        refreshTerminalPeople()
    }

    func refreshTerminalPeople() {
        updateTerminalPeople { _ in }
    }

    private func restoreDeviceListHistory(for identity: PairingIdentity) {
        let migrationKey = role.devicePreferencesKey + ".deviceListMigrated." + identity.fingerprint
        guard !cloudPreferences.bool(forKey: migrationKey) else { return }
        var restored = Set<String>()
        var checkedAllRoutes = true
        for device in terminalPeople.flatMap(\.devices) where device.isListed != true {
            do {
                if try pushRouteStore.route(for: device.id, direction: .incoming) != nil { restored.insert(device.id) }
            } catch {
                checkedAllRoutes = false // Retry after Keychain becomes available.
            }
        }
        addToDeviceList(restored)
        if checkedAllRoutes { cloudPreferences.set(true, forKey: migrationKey) }
    }

    private func addToDeviceList(_ fingerprints: Set<String>) {
        guard role == .mac, !fingerprints.isEmpty else { return }
        guard terminalPeople.contains(where: { person in
            person.devices.contains { fingerprints.contains($0.id) && $0.isListed != true }
        }) else { return }
        updateTerminalPeople { people in
            for person in people.indices {
                for device in people[person].devices.indices where fingerprints.contains(people[person].devices[device].id) {
                    people[person].devices[device].isListed = true
                }
            }
        }
    }

    @discardableResult
    private func updateTerminalPeople(_ change: (inout [TerminalPerson]) -> Void) -> Bool {
        guard role == .mac, let identity else { return false }
        let people: [TerminalPerson]
        do {
            let registrations = try identity.registeredPeerDataStoreIdentifiers()
            confirmedOwnTerminalDevices = confirmedOwnTerminalDevices.filter { registrations[$0.key] == $0.value }
            let store = TerminalPeopleStore(identity: identity)
            people = try store.update(registrations: registrations) { people in
                let knownDevices = Set(people.flatMap { $0.devices.map(\.id) })
                for (fingerprint, registration) in registrations.sorted(by: { $0.key < $1.key }) where !knownDevices.contains(fingerprint) {
                    let discoveredName = personalDevices.first(where: { $0.id == fingerprint })?.name
                    let name = discoveredName.flatMap(TerminalPerson.normalizedName) ?? ""
                    people.append(TerminalPerson(device: .init(id: fingerprint, name: name, registrationID: registration,
                                                              groupTerminalAllowed: false)))
                }
                change(&people)
            }
        } catch {
            self.error = error.localizedDescription
            invalidateCachedReceiverPermissions()
            return false
        }
        let visiblePeople = people.map { person in
            var visible = person
            visible.sharesAppleAccount = visible.devices.contains { confirmedOwnTerminalDevices[$0.id] != nil }
            return visible
        }
        if terminalPeople != visiblePeople { terminalPeople = visiblePeople }
        let preference = peerFingerprint.map { receiverServices(for: $0).terminalEnabled } ?? false
        if remoteTerminalPreference != preference { remoteTerminalPreference = preference }
        updateRemoteTerminalAuthorization()
        for session in incomingRegisteredSessions { session.updateRemoteTerminalAuthorization() }
        return true
    }

    private func invalidateCachedReceiverPermissions() {
        terminalPeople = []
        remoteTerminalPreference = false
        confirmedOwnTerminalDevices.removeAll()
        for session in [self] + incomingRegisteredSessions {
            session.updateRemoteTerminalAuthorization()
            if session.localScreenGrant != nil || session.registeredScreenDisplayID != nil {
                session.withdrawReceiverScreenGrant()
            }
            session.files.hostAuthorizationRevoked()
            session.browser.refreshPermission()
        }
    }

    func terminalPerson(for fingerprint: String) -> TerminalPerson? {
        if incomingPeerFingerprint != nil, let deviceListOwner {
            return deviceListOwner.terminalPerson(for: fingerprint)
        }
        guard let registration = identity?.browserDataStoreIdentifier(for: fingerprint) else { return nil }
        return terminalPeople.first { $0.devices.contains { $0.id == fingerprint && $0.registrationID == registration } }
    }

    private func updateRemoteTerminalAuthorization() {
        defer { files.hostTerminalPermissionChanged() }
        let services = authenticatedIncomingTerminalPeer.map(receiverServices(for:)) ?? ReceiverServices()
        let available = phase == .connected && canShareLocalTerminal && incomingCloudAccount != .revoked
        let permitted = available && (isGuestTerminal ? guestTerminalAllowed : services.terminalEnabled)
        let writable = permitted && (isGuestTerminal ? guestTerminalInputConsent : services.terminalInputAllowed)
        guard allowRemoteTerminal != permitted || allowRemoteTerminalInput != writable else { return }
        allowRemoteTerminal = permitted
        allowRemoteTerminalInput = writable
        if !permitted {
            viewerWantsTabDetails = false
            tabDetailSubscriptions.removeAll()
        }
        if !isConnectingToPeer, terminalChannelReady { publishTerminalPermission() }
        for (id, stream) in hostedTerminals {
            if permitted { stream.terminal.setRemoteWritable(writable, for: stream.attachmentID) }
            else { endLocalTerminalAttachment(id, reason: "control.remote.permission.revoked") }
        }
        publishLocalTerminalTabs(force: true)
    }

    private func publishTerminalPermission() {
        let alerts = registeredScreenPeer != nil && isConnectionRouteEnabled(.apns)
        if connectedPushPeer != nil {
            if pushChallenge == nil { pushChallenge = UUID() }
        } else {
            pushChallenge = nil
            pushRequest = nil
        }
        enqueue(.permission(allowRemoteTerminal, allowsInput: allowRemoteTerminalInput, supportsSplit: true,
                            maximumAttachments: TerminalTabInfo.maximumOpenTabs, supportsAlerts: alerts ? true : nil,
                            supportsDisplayResume: !isGuestTerminal && allowRemoteTerminal ? true : nil,
                            pushChallenge: pushChallenge))
    }

    private func localTerminalChanged(id: UUID, state: TerminalState) {
        if case let .closed(reason) = state {
            for (streamID, stream) in hostedTerminals where stream.terminal.id == id {
                endLocalTerminalAttachment(streamID, reason: reason)
            }
        }
        publishLocalTerminalTabs()
        for session in incomingRegisteredSessions { session.localTerminalChanged(id: id, state: state) }
    }

    /// Limit snapshots of the whole tab strip when a program updates its
    /// status rapidly. Permission and explicit catalog requests stay immediate.
    private func scheduleTerminalCatalog() {
        guard pendingTerminalCatalog == nil else { return }
        pendingTerminalCatalog = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self else { return }
            self.pendingTerminalCatalog = nil
            self.publishLocalTerminalTabs()
            for session in self.incomingRegisteredSessions { session.publishLocalTerminalTabs() }
        }
    }

    private var canSendTabDetails: Bool {
        viewerWantsTabDetails && remoteRequestedTerminalTabs && terminalChannelReady &&
            allowRemoteTerminal && canShareLocalTerminal && registeredScreenPeer != nil
    }

    private func updateTabDetailSubscriptions() {
        guard canSendTabDetails else {
            tabDetailSubscriptions.removeAll()
            return
        }
        let active = localTerminals.filter { $0.state == .active }
        let ids = Set(active.map(\.id))
        tabDetailSubscriptions = tabDetailSubscriptions.filter { ids.contains($0.key) }
        for terminal in active where tabDetailSubscriptions[terminal.id] == nil {
            let id = terminal.id
            tabDetailSubscriptions[id] = terminal.tabDetailChanges.sink { [weak self] details in
                guard let self, self.canSendTabDetails else { return }
                self.enqueue(.tabDetails(tabID: id, details: details))
            }
        }
    }

    private func publishLocalTerminalTabs(force: Bool = false) {
        guard role == .mac, !isConnectingToPeer, terminalChannelReady,
              remoteRequestedTerminalTabs else { return }
        let allowed = allowRemoteTerminal && canShareLocalTerminal
        let allowsCreation = canManageLocalTerminalTabs && workspaceHasCapacity
        let tabs = allowed
            ? localTerminals.filter { $0.state == .active }.map {
                TerminalTabInfo(id: $0.id, number: $0.number, title: $0.tabTitle,
                                status: $0.programStatus, statusStartedAt: $0.statusStartedAt)
            }
            : []
        guard force || tabs != lastPublishedTerminalTabs else { return }
        lastPublishedTerminalTabs = tabs
        if tabs.isEmpty {
            enqueue(.tabs([], allowsCreation: allowsCreation))
        } else {
            for start in stride(from: 0, to: tabs.count, by: TerminalFrame.maxTabsPerFrame) {
                let end = min(start + TerminalFrame.maxTabsPerFrame, tabs.count)
                enqueue(.tabs(Array(tabs[start..<end]), more: end < tabs.count, allowsCreation: allowsCreation))
            }
        }
        // The viewer must know the tab ID before any of its hints arrive.
        updateTabDetailSubscriptions()
    }

    private func attachLocalTerminalPeer(id: UUID, tabID: UUID, columns: Int, rows: Int,
                                         supportsSharedSize: Bool, supportsOutputFlow: Bool) {
        guard hostedTerminals[id] == nil else { return }
        guard allowRemoteTerminal, canShareLocalTerminal else {
            enqueue(.ended(id: id, reason: "terminal.remote.control.permission.hint"))
            return
        }
        guard hostedTerminals.count < TerminalTabInfo.maximumOpenTabs, !hostedTerminals.values.contains(where: { $0.terminal.id == tabID }) else {
            enqueue(.ended(id: id, reason: "terminal.split.unavailable"))
            return
        }
        guard let terminal = localTerminals.first(where: { $0.state == .active && $0.id == tabID }) else {
            enqueue(.ended(id: id, reason: "terminal.remote.not.open"))
            return
        }
        guard terminal.canAttachRemote(supportsSharedSize: supportsSharedSize) else {
            enqueue(.ended(id: id, reason: "terminal.tab.protocol.update"))
            return
        }
        let stream = HostedTerminalAttachment(displayID: id, terminal: terminal, usesOutputFlow: supportsOutputFlow)
        hostedTerminals[id] = stream
        let joined = terminal.attachRemote(id: stream.attachmentID, writable: allowRemoteTerminalInput, columns: columns, rows: rows,
                                           supportsSharedSize: supportsSharedSize) { [weak self, weak stream] update in
            guard let self, let stream, self.hostedTerminals[stream.displayID] === stream else { return }
            let id = stream.displayID
            if stream.suspended {
                stream.needsSnapshot = true
                if case let .failed(reason) = update { self.endLocalTerminalAttachment(id, reason: reason) }
                return
            }
            switch update {
            case let .grid(columns, rows):
                self.enqueue(.grid(id: id, columns: columns, rows: rows))
            case let .ownership(canResize, shared):
                if supportsSharedSize { self.enqueue(.sizeControl(id: id, canResize: canResize, shared: shared)) }
            case let .opened(snapshot):
                stream.ready = true
                self.remoteTerminalAttached = true
                if supportsOutputFlow { self.enqueue(.outputFlow(id: id)) }
                guard self.hostedTerminals[id] === stream else { return }
                self.enqueue(.opened(id: id))
                if self.hostedTerminals[id] === stream {
                    self.enqueueBytes(snapshot, id: id, outgoingFromHost: true)
                }
            case let .output(bytes):
                self.enqueueBytes(bytes, id: id, outgoingFromHost: true)
            case let .failed(reason):
                self.endLocalTerminalAttachment(id, reason: reason)
            }
        }
        guard hostedTerminals[id] === stream else { return }
        guard joined else {
            endLocalTerminalAttachment(id, reason: "terminal.mac.connect.failed")
            return
        }
        stream.profileChanges = terminalProfiles.$profile.removeDuplicates().sink { [weak self, weak stream] profile in
            guard let self, let stream, !stream.suspended,
                  self.hostedTerminals[stream.displayID] === stream, self.allowRemoteTerminal else { return }
            self.enqueue(.appearance(id: stream.displayID, profile: profile))
        }
    }

    private func resumeLocalTerminalPeer(_ id: UUID, as newID: UUID) {
        guard hostedTerminals[newID] == nil else { return }
        guard allowRemoteTerminal, canShareLocalTerminal, let stream = hostedTerminals[id], stream.suspended else {
            enqueue(.ended(id: newID, reason: "terminal.remote.not.open"))
            return
        }
        hostedTerminals.removeValue(forKey: id)
        stream.displayID = newID
        stream.suspended = false
        hostedTerminals[newID] = stream
        enqueue(.appearance(id: newID, profile: terminalProfiles.profile))
        if !stream.needsSnapshot {
            stream.ready = true
            enqueue(.outputFlow(id: newID, preservesDisplay: true))
            enqueue(.opened(id: newID))
        } else if !stream.terminal.refreshRemote(id: stream.attachmentID) {
            endLocalTerminalAttachment(newID, reason: "terminal.remote.not.open")
        }
    }

    private func discardPendingOutput(for stream: HostedTerminalAttachment) {
        outbox.removeAll { frame in
            guard frame.hostAttachmentID == stream.displayID else { return false }
            queuedBytes -= frameCost(frame)
            return true
        }
        stream.queuedFrames = 0
        stream.queuedBytes = 0
        stream.unconsumedOutput = 0
        stream.outputDeadline = nil
    }

    private func detachLocalTerminalPeer(_ id: UUID) {
        guard let stream = hostedTerminals.removeValue(forKey: id) else { return }
        stream.profileChanges = nil
        remoteTerminalAttached = hostedTerminals.values.contains(where: { $0.ready || $0.suspended })
        discardPendingOutput(for: stream)
        stream.terminal.detachRemote(id: stream.attachmentID)
    }

    private func updateTerminalSenderPressure(_ stream: HostedTerminalAttachment) {
        // Leave room for the current PTY read and for terminal control frames.
        let paused = stream.queuedBytes >= (stream.outputPaused ? 384 : 640) * 1024 ||
            stream.queuedFrames >= (stream.outputPaused ? 768 : 1280)
        guard stream.outputPaused != paused else { return }
        stream.outputPaused = paused
        stream.terminal.setRemoteOutputPaused(paused, for: stream.attachmentID)
    }

    private func endLocalTerminalAttachment(_ id: UUID, reason: String) {
        guard hostedTerminals[id] != nil else { return }
        detachLocalTerminalPeer(id)
        enqueue(.ended(id: id, reason: reason))
    }

    /// An exhausted receive window may hold up its own pane only. Within each pane
    /// output, resize and appearance frames retain their original order.
    private func nextHostTerminalFrameIndex() -> Int? {
        var stalled: Set<UUID> = []
        for (index, frame) in outbox.enumerated() {
            guard let id = frame.hostAttachmentID, let stream = hostedTerminals[id] else { return index }
            if stalled.contains(id) { continue }
            guard case let .output(_, bytes) = frame, stream.usesOutputFlow,
                  bytes.count > TerminalFrame.outputWindow - stream.unconsumedOutput else {
                stream.outputDeadline = nil
                return index
            }
            if let deadline = stream.outputDeadline, ContinuousClock.now >= deadline {
                GuestDiagnostics.record("host.terminal.display-timeout")
                endLocalTerminalAttachment(id, reason: TerminalFrame.displayTimeout)
                return nextHostTerminalFrameIndex()
            }
            if stream.outputDeadline == nil { stream.outputDeadline = .now + .seconds(30) }
            stalled.insert(id)
        }
        return nil
    }
    #endif

    private func enqueueBytes(_ bytes: Data, id: UUID, outgoingFromHost: Bool) {
        var start = bytes.startIndex
        while start < bytes.endIndex && terminalChannelReady {
            let end = min(start + TerminalFrame.maxChunk, bytes.endIndex)
            let chunk = bytes.subdata(in: start..<end)
            enqueue(outgoingFromHost ? .output(id: id, bytes: chunk) : .input(id: id, bytes: chunk))
            start = end
        }
    }

    private func frameCost(_ frame: TerminalFrame) -> Int {
        switch frame {
        case let .pushSetup(_, _, sealed): return sealed.utf8.count + 192
        case let .output(_, bytes), let .input(_, bytes): return bytes.count + 128
        case let .tabs(tabs, _, _): return tabs.reduce(128) { $0 + $1.title.utf8.count * 2 + 168 }
        case let .tabDetails(_, details):
            return 128 + 2 * ((details.title?.utf8.count ?? 0) + (details.directory?.utf8.count ?? 0))
        default: return 1024
        }
    }

    private func enqueue(_ frame: TerminalFrame) {
        guard terminalChannelReady else { return }
        #if os(macOS)
        // A busy shell may change its title faster than a slow viewer can
        // receive it. Keep just the latest hint, after its catalog entry.
        if case let .tabDetails(id, _) = frame, let previous = outbox.lastIndex(where: {
            if case let .tabDetails(other, _) = $0 { return id == other }
            return false
        }) {
            queuedBytes -= frameCost(outbox.remove(at: previous))
        }
        let stream = frame.hostAttachmentID.flatMap { hostedTerminals[$0] }
        if frame.hostAttachmentID != nil && stream == nil { return }
        // Control and catalog traffic have their own budget when multiple PTYs are producing output.
        let budgetBytes = stream?.queuedBytes ?? (queuedBytes - hostedTerminals.values.reduce(0) { $0 + $1.queuedBytes })
        let budgetFrames = stream?.queuedFrames ?? (outbox.count - hostedTerminals.values.reduce(0) { $0 + $1.queuedFrames })
        #else
        let budgetBytes = queuedBytes
        let budgetFrames = outbox.count
        #endif
        let cost: Int
        if case let .output(id, bytes) = frame, case .output(id, var pending)? = outbox.last,
           pending.count + bytes.count <= TerminalFrame.maxChunk, budgetBytes + bytes.count <= 1_048_576 {
            // Batch adjacent output without moving it past a resize or any other control frame.
            outbox.removeLast()
            pending.append(bytes)
            outbox.append(.output(id: id, bytes: pending))
            cost = bytes.count
        } else {
            cost = frameCost(frame)
            guard budgetBytes + cost <= 1_048_576, budgetFrames < 2048 else {
                #if os(macOS)
                if case .tabDetails = frame { return }
                if let id = frame.hostAttachmentID {
                    endLocalTerminalAttachment(id, reason: "screen.sharing.backpressure")
                    return
                }
                #endif
                failTerminal(L("screen.sharing.backpressure"), allowRecovery: true)
                return
            }
            outbox.append(frame)
            #if os(macOS)
            stream?.queuedFrames += 1
            #endif
        }
        queuedBytes += cost
        #if os(macOS)
        if let stream {
            stream.queuedBytes += cost
            updateTerminalSenderPressure(stream)
        }
        #endif
        guard writer == nil else { return }
        writer = Task { [weak self] in
            guard let self else { return }
            // One writer preserves byte order across the asynchronous WebKit bridge.
            while !Task.isCancelled, !self.outbox.isEmpty {
                #if os(macOS)
                guard let index = self.nextHostTerminalFrameIndex() else {
                    do { try await Task.sleep(for: .milliseconds(20)) }
                    catch { break }
                    continue
                }
                #else
                let index = self.outbox.startIndex
                #endif
                let frame = self.outbox.remove(at: index)
                let cost = self.frameCost(frame)
                self.queuedBytes -= cost
                if case let .pushSetup(challenge, request, _) = frame {
                    guard challenge == self.pushChallenge, request == self.pushRequest, self.connectedPushPeer != nil else { continue }
                }
                #if os(macOS)
                if case let .tabDetails(tabID, _) = frame,
                   !self.canSendTabDetails || self.tabDetailSubscriptions[tabID] == nil { continue }
                var reservedOutput: (stream: HostedTerminalAttachment, count: Int)?
                if let id = frame.hostAttachmentID, let stream = self.hostedTerminals[id] {
                    if case let .output(_, bytes) = frame, stream.usesOutputFlow {
                        stream.unconsumedOutput += bytes.count
                        reservedOutput = (stream, bytes.count)
                    }
                    stream.queuedBytes -= cost
                    stream.queuedFrames -= 1
                    self.updateTerminalSenderPressure(stream)
                }
                #endif
                do {
                    let submitted = try await self.transport.sendTerminal(frame)
                    #if os(macOS)
                    if !submitted, let reservedOutput {
                        reservedOutput.stream.unconsumedOutput = max(0, reservedOutput.stream.unconsumedOutput - reservedOutput.count)
                    }
                    #endif
                    if !submitted, !Task.isCancelled, case let .createTab(requestID) = frame,
                       self.tabCreationRequest == requestID {
                        self.finishTabCreation(error: L("terminal.tab.reconnect.hint"))
                    }
                } catch {
                    if !Task.isCancelled { self.failTerminal(error.localizedDescription, allowRecovery: error is TerminalSendError) }
                    return
                }
            }
            if !Task.isCancelled { self.writer = nil }
        }
    }

    private func failTerminal(_ reason: String, allowRecovery: Bool = false) {
        clearTerminal()
        if isConnectingToPeer { terminalState = .closed(reason) } else { error = reason }
        let attempt = generation
        Task { [weak self] in
            guard let self, self.generation == attempt else { return }
            await self.transport.closeTerminalChannel(allowRecovery: allowRecovery)
        }
    }

    private func clearTerminal() {
        #if os(iOS)
        terminalDetailViewers.removeAll()
        remoteTerminalTabDetails = [:]
        receivedTerminalPermission = false
        resetTerminalAlerts()
        terminalKeyboardLayout.reset()
        #endif
        pendingTerminalReturn = nil
        if authorizedTerminalReturn != nil { authorizedTerminalReturn = nil }
        finishTabCreation()
        tabsAwaitingClosure.removeAll()
        remoteTabClosureError = nil
        openTimeout?.cancel()
        openTimeout = nil
        writer?.cancel()
        writer = nil
        outbox.removeAll()
        queuedBytes = 0
        terminalChannelReady = false
        pushChallenge = nil
        pushRequest = nil
        remoteTerminalAllowed = false
        remoteTerminalInputAllowed = false
        guestTerminalConsent = false
        guestTerminalInputConsent = false
        remoteAllowsTabCreation = false
        #if os(macOS)
        acceptsLiveTerminalAlerts = false
        acceptsNotificationActions = false
        liveAlertHistory.removeAll()
        liveAlertChannel = UUID()
        allowRemoteTerminal = false
        allowRemoteTerminalInput = false
        remoteRequestedTerminalTabs = false
        viewerWantsTabDetails = false
        tabDetailSubscriptions.removeAll()
        createdTabsByRequest.removeAll()
        lastPublishedTerminalTabs = nil
        for id in hostedTerminals.keys { detachLocalTerminalPeer(id) }
        if isGuestTerminal { onEndGuestTerminals?() }
        #endif
        remoteTerminalRequested = false
        remoteAttachmentLimit = 1
        supportsDisplayResume = false
        supportsExistingTabLookup = false
        clearWindowTerminals(sendClose: false)
        remoteTerminalSplitSupported = false
        primaryTerminal.clear(sendClose: false)
        secondaryTerminal?.clear(sendClose: false)
        secondaryTerminal = nil
        remoteTerminalTabsAvailable = false
        viewedTerminalCompletions.reconcile(with: [])
        remoteTerminalTabs = []
        pendingRemoteTerminalTabs.removeAll()
        preferredTerminalTabOnReconnect = nil
        pendingRemoteTerminalTabIDs.removeAll()
    }
}

extension SessionModel {
    var canStartRegistration: Bool { handshakeRegistration == nil && registrationAvailable }

    private var registrationAvailable: Bool {
        !isGuestTerminal && outgoingPeerFingerprint == nil && incomingPeerFingerprint == nil && (phase == .idle || phase == .ended) &&
            !registrationBusy && !cloudBusy && !pushBusy && personalPairing == nil && !personalDiscoveryBusy
    }

    var canSetUpPush: Bool { isConnectionRouteEnabled(.apns) && canStartRegistration }

    var canUseRegistrationInvite: Bool { canRegisterByHandshake || canSetUpPush }
    var registrationPushDestination: KeyExchangeBridge.Registration? {
        guard isConnectionRouteEnabled(.apns), let pushRegistration else { return nil }
        return (pushRegistration.token, pushRegistration.environment, role.pushTopic)
    }

    func updatePushDeviceToken(_ data: Data, environment: String = "sandbox") {
        guard isConnectionRouteEnabled(.apns) else { return }
        let token = APNSGateway.hexToken(data)
        guard !token.isEmpty, environment == "sandbox" || environment == "production" else {
            reportPushRegistrationFailure(APNSGatewayError.invalidToken)
            return
        }
        guard token != pushRegistration?.token || environment != pushRegistration?.environment else { return }
        pushRegistration = (token, environment)
        if let running = handshakeRegistration, running.localPush != nil { running.cancel() }
        pushDeviceTokenAvailable = true
        if !joiningRegistration { clearPushPairingQR() }
        let stale = hasStalePushRoute(token: token, environment: environment)
        let destinationID = APNSGateway.diagnosticDestinationID(token: token, environment: environment)
        pushProgress.recordRegistration(stale ? .tokenRegisteredWithStaleRoute : .tokenRegistered, destinationID: destinationID)
        GuestDiagnostics.record("push.registration.route topic=\(role.pushTopic) environment=\(environment)")
        if stale {
            pushStatus = role == .mac ? L("push.mac.token.changed") :
                L("push.device.token.changed")
        } else if !registrationBusy {
            pushStatus = nil
        }
        let pending = pushOffersAwaitingRegistration
        pushOffersAwaitingRegistration.removeAll()
        if !pending.isEmpty {
            Task {
                for offer in pending {
                    _ = await processPushOffer(offer.signal, receivedAt: offer.receivedAt, progressID: offer.progressID)
                }
            }
        }
    }

    func reportPushRegistrationFailure(_ reason: Error) {
        guard isConnectionRouteEnabled(.apns) else {
            pushRegistration = nil
            pushDeviceTokenAvailable = false
            return
        }
        pushProgress.recordRegistration(.failed(.registration))
        pushRegistration = nil
        if let active = handshakeRegistration, active.localPush != nil { active.fail(reason) }
        for offer in pushOffersAwaitingRegistration {
            pushProgress.record(.failed(.registration), for: offer.progressID)
        }
        pushOffersAwaitingRegistration.removeAll()
        pushDeviceTokenAvailable = false
        if !joiningRegistration { clearPushPairingQR() }
        pushStatus = L(.pushRegistrationFailed(reason.localizedDescription))
    }

    func usePushRegistration(from setup: SessionModel) {
        let next = isConnectionRouteEnabled(.apns) && setup.isConnectionRouteEnabled(.apns) ? setup.pushRegistration : nil
        guard next?.token != pushRegistration?.token || next?.environment != pushRegistration?.environment else { return }
        pushRegistration = next
        pushDeviceTokenAvailable = pushRegistration != nil
        #if os(iOS)
        refreshTerminalAlerts()
        #endif
    }

    // The setup model owns the OS registration. Both receiving sessions and outgoing
    // links follow it, including a token arriving after WebRTC was already connected.
    private func followPushRegistration(from setup: SessionModel) {
        pushSetupOwner = setup
        usePushRegistration(from: setup)
        pushRegistrationObserver = setup.pushRegistrationChanges.sink { [weak self, weak setup] in
            guard let self, let setup else { return }
            self.usePushRegistration(from: setup)
        }
    }

    private var connectedPushPeer: (identity: PairingIdentity, code: String, local: KeyExchangeBridge.Registration, offer: UUID)? {
        guard phase == .connected, terminalChannelReady, !isGuestTerminal, let offerID,
              let route = registeredConnectionRoute, isConnectionRouteEnabled(route),
              let local = registrationPushDestination, let identity, let keys = signalingKeys,
              keys.peer.fingerprint == peerFingerprint, let registration = connectedRegistration,
              let code = try? identity.connectedPeerCode(keys, registration: registration, outgoing: isConnectingToPeer)
        else { return nil }
        #if os(macOS)
        if !isConnectingToPeer && registeredScreenPeer != keys.peer.fingerprint { return nil }
        #else
        guard isConnectingToPeer else { return nil }
        #endif
        return (identity, code, local, offerID)
    }

    private func localPushRegistrationChanged() {
        pushRequest = nil
        if !isConnectingToPeer { pushChallenge = nil }
        pushRegistrationChanges.send()
        guard phase == .connected, terminalChannelReady else { return }
        if isConnectingToPeer { requestConnectedPushSetup() }
        #if os(macOS)
        if !isConnectingToPeer { publishTerminalPermission() }
        #endif
    }

    // The challenge advertises readiness without sending the Mac's destination.
    // Older viewers ignore it. No grant goes to an older or opted-out host.
    private func requestConnectedPushSetup() {
        guard isConnectingToPeer, let challenge = pushChallenge, pushRequest == nil,
              let peer = connectedPushPeer else { return }
        let setup = APNSGateway.ConnectedSetup(offer: peer.offer, challenge: challenge, request: UUID())
        guard let sealed = try? setup.seal(by: peer.identity, to: peer.code, local: peer.local, repliesOnly: true) else { return }
        pushRequest = setup.request
        enqueue(.pushSetup(challenge: challenge, request: setup.request, sealedGrant: sealed))
    }

    private func receiveConnectedPushSetup(challenge: UUID, request: UUID, sealed: String) {
        guard challenge == pushChallenge, let peer = connectedPushPeer,
              isConnectingToPeer ? pushRequest == request : pushRequest != request else { return }
        let setup = APNSGateway.ConnectedSetup(offer: peer.offer, challenge: challenge, request: request)
        do {
            var route = try setup.open(sealed, by: peer.identity, from: peer.code, local: peer.local, hosting: !isConnectingToPeer)
            let reply = isConnectingToPeer ? nil : try setup.seal(by: peer.identity, to: peer.code, local: peer.local, repliesOnly: false)
            let direction: APNSRoute.Direction = isConnectingToPeer ? .outgoing : .incoming
            guard route.peerFingerprint == peerFingerprint, try route.direction == direction else { return }
            let saved = try pushRouteStore.route(for: route.peerFingerprint, direction: direction)
            if saved?.matchesAuthorization(route, from: peer.code) != true {
                route.learnedOnConnection = saved == nil ? true : saved?.learnedOnConnection
                try pushRouteStore.save(route)
                objectWillChange.send()
                pushSetupOwner?.objectWillChange.send()
                (pushSetupOwner ?? self).clearResolvedPushWarning()
            }
            // Only acknowledge a durable return route. A lost response is repaired on reconnect.
            if let reply {
                pushRequest = request
                enqueue(.pushSetup(challenge: challenge, request: request, sealedGrant: reply))
            } else {
                pushRequest = nil
            }
        } catch {
            // Optional setup failure must never interrupt a working peer connection.
            GuestDiagnostics.record("push.connected-setup.failed")
        }
    }

    private func hasStalePushRoute(token: String, environment: String) -> Bool {
        let directions: [APNSRoute.Direction] = role == .mac ? [.incoming, .outgoing] : [.outgoing]
        return registeredPeerFingerprints.contains { fingerprint in
            directions.contains { direction in
                guard let route = try? pushRouteStore.route(for: fingerprint, direction: direction),
                      direction == .incoming || route.usesBilateralPush else { return false }
                return !route.matchesLocal(token: token, environment: environment)
            }
        }
    }

    private func clearResolvedPushWarning() {
        guard let local = pushRegistration, pushStatus == (role == .mac ? L("push.mac.token.changed") : L("push.device.token.changed")),
              !hasStalePushRoute(token: local.token, environment: local.environment) else { return }
        pushStatus = nil
    }

    func clearPushPairingQR() {
        if registrationInvite != nil || registrationBusy || lastEnrollmentReply != nil { cancelKeyRegistration() }
        pushPairingQR = nil
    }

    func cancelKeyRegistration() {
        registrationGeneration = UUID()
        pendingPushEnrollment?.reply.finish()
        pendingPushEnrollment = nil
        lastEnrollmentReply = nil
        joiningRegistration = false
        registrationFingerprintCheck = nil
        registrationApproval?.resume(throwing: CancellationError())
        registrationApproval = nil
        registrationJob?.cancel()
        registrationJob = nil
        registrationExpiry?.cancel()
        registrationExpiry = nil
        registrationDeadline = nil
        registrationChannel?.close()
        registrationChannel = nil
        registrationInvite = nil
        pushPairingQR = nil
        registrationCode = nil
        registrationBusy = false
        registrationComplete = false
        registrationError = nil
        armCloudListener()
    }

    private func makeKeyInvite(mode: KeyExchangeMode, guestCode: String?, method: KeyRegistrationMethod = .qr,
                               bilateral: Bool = true) throws -> KeyExchangeInvite {
        guard role == .mac, !isGuestTerminal, outgoingPeerFingerprint == nil, let identity else {
            throw APNSGatewayError.unpaired
        }
        guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
        return try KeyExchangeBridge.makeInvite(identity: identity, token: local.token, environment: local.environment,
                                                gatewayURL: APNSGateway.serviceURL(for: local.environment), mode: mode,
                                                guestCode: guestCode, method: method, bilateral: bilateral)
    }

    func makeGuestKeyInvite(guestCode: String, method: KeyRegistrationMethod = .qr) throws -> KeyExchangeInvite {
        guard GuestExchangeMethod.qr.isEnabled(in: cloudPreferences) else { throw GuestExchangeMethod.Disabled() }
        return try makeKeyInvite(mode: .guest, guestCode: guestCode, method: method)
    }

    func openGuestKeyChannel(_ invite: KeyExchangeInvite, notice: KeyExchangeNotice) async throws -> KeyExchangeChannel {
        guard GuestExchangeMethod.qr.isEnabled(in: cloudPreferences) else { throw GuestExchangeMethod.Disabled() }
        guard role == .mac, !isGuestTerminal, outgoingPeerFingerprint == nil, let identity, invite.mode == .guest,
              invite.ownerCode == identity.pairingCode, invite.accepts(notice) else { throw APNSGatewayError.invalidQR }
        return try await KeyExchangeBridge.openMac(invite, notice: notice, identity: identity, stunURL: configuredSTUN())
    }

    func issueMacRegistrationQR(bilateral: Bool = true) {
        issueMacRegistration(method: .qr, bilateral: bilateral)
    }

    func issueMacRegistrationCode() {
        issueMacRegistration(method: .code)
    }

    private func issueMacRegistration(method: KeyRegistrationMethod, bilateral: Bool = true) {
        guard role == .mac, canSetUpPush else { return }
        cancelKeyRegistration()
        do {
            let invite = try makeKeyInvite(mode: .registration, guestCode: nil, method: method, bilateral: bilateral)
            registrationInvite = invite
            if method == .code { registrationCode = invite.qr } else { pushPairingQR = invite.qr }
            scheduleRegistrationExpiry(invite)
        } catch { registrationError = error.localizedDescription }
    }

    @discardableResult
    func joinMacRegistrationQR(_ qr: String) async -> Bool {
        await joinMacRegistration(qr, method: .qr)
    }

    @discardableResult
    func joinMacRegistrationCode(_ code: String, onStart: ((UUID) -> Void)? = nil) async -> Bool {
        await joinMacRegistration(code.trimmingCharacters(in: .whitespacesAndNewlines), method: .code, onStart: onStart)
    }

    private func joinMacRegistration(_ value: String, method: KeyRegistrationMethod, onStart: ((UUID) -> Void)? = nil) async -> Bool {
        guard canSetUpPush, let identity else { return false }
        cancelKeyRegistration()
        do {
            onStart?(registrationGeneration)
            let invite: KeyExchangeInvite
            if value.hasPrefix(SignalQR.Kind.handshake.prefix) {
                let combined = try HandshakeInvite(code: value)
                guard !isConnectionRouteEnabled(.signaling), let push = combined.push else {
                    throw HandshakeIssue.noCommonRoute
                }
                // A copied QR may be pasted. Use the method signed by the Mac.
                invite = push
            } else {
                invite = try KeyExchangeBridge.readInvite(value, mode: .registration, method: method)
            }
            guard invite.ownerCode != identity.pairingCode else { throw APNSGatewayError.wrongDevice }
            guard invite.supportsBilateralPush || invite.supportsDirectChannel else {
                throw APNSGatewayError.requiresReregistration
            }
            guard pushRegistration != nil else { throw APNSGatewayError.invalidToken }
            scheduleRegistrationExpiry(invite)
            return await runRegistration(invite, identity: identity, notice: nil)
        } catch APNSGatewayError.invalidQR where method == .code {
            if value.hasPrefix(KeyRegistrationMethod.code.prefix(for: .guest)) {
                registrationError = L("guest.code.paste.hint")
            } else {
                registrationError = L("invitation.code.unreadable")
            }
            return false
        } catch APNSGatewayError.invalidURL {
            registrationError = L("invitation.gateway.refused")
            return false
        } catch APNSGatewayError.expired where method == .code {
            registrationError = L("invitation.code.destination.expired")
            return false
        } catch APNSGatewayError.wrongDevice where method == .code {
            registrationError = L("pairing.code.from.self")
            return false
        } catch {
            registrationError = error.localizedDescription
            return false
        }
    }

    func receiveRegistrationNotice(_ notice: KeyExchangeNotice) async {
        guard isConnectionRouteEnabled(.apns), pushRegistration != nil else { return }
        if let cached = lastEnrollmentReply, !registrationBusy, notice.isEnrollment, let frame = notice.frame, frame == cached.notice.frame,
           notice.attempt == cached.notice.attempt, cached.invite.accepts(notice), registeredPeerFingerprints.contains(cached.peer) {
            let current = registrationGeneration
            registrationBusy = true
            do {
                try await sendRegistrationPush(cached.request)
                GuestDiagnostics.record("push.enrollment.reply.resent")
                if current == registrationGeneration { registrationComplete = true; registrationError = nil }
            } catch {
                if current == registrationGeneration { registrationError = error.localizedDescription }
            }
            if current == registrationGeneration { registrationBusy = false }
            return
        }
        guard role == .mac, registrationAvailable, let identity else { return }
        let invite: KeyExchangeInvite
        if let session = handshakeRegistration {
            guard session.hosting, session.state == .inviting, isHandshakeAllowed(session),
                  let push = session.invitation.push, push.accepts(notice) else { return }
            // Claim the joint invitation on the main actor before the first suspension.
            // A verified exchange hello in .comparing already owns the invitation.
            if notice.isEnrollment {
                guard let frame = notice.frame,
                      let hello = try? identity.openEnrollment(frame, context: push.encryptionContext(attempt: notice.attempt, reply: false)),
                      (try? APNSGateway.enrollmentRequester(in: hello, identity: identity, invite: push, attempt: notice.attempt)) != nil
                else { return }
            }
            invite = push
            session.handoffToPush()
            scheduleRegistrationExpiry(push)
        } else {
            guard let active = registrationInvite, active.accepts(notice) else { return }
            invite = active
        }
        // Consume the invitation before awaiting Worker I/O. Duplicate pushes, other
        // invitation types, and pushes for a sheet that has closed cannot enrol a peer.
        registrationInvite = nil
        pushPairingQR = nil
        registrationCode = nil
        _ = await runRegistration(invite, identity: identity, notice: notice)
    }

    private func scheduleRegistrationExpiry(_ invite: KeyExchangeInvite) {
        registrationDeadline = invite.expires
        let current = registrationGeneration
        registrationExpiry?.cancel()
        registrationExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, invite.expires.timeIntervalSinceNow))) }
            catch { return }
            guard let self, self.registrationGeneration == current else { return }
            self.cancelKeyRegistration()
            self.registrationError = invite.method == .code ? L("invitation.code.expired") :
                L("pairing.qr.expired")
        }
    }

    private func runRegistration(_ invite: KeyExchangeInvite, identity: PairingIdentity,
                                 notice: KeyExchangeNotice?) async -> Bool {
        let current = registrationGeneration
        registrationBusy = true
        joiningRegistration = notice == nil
        pauseCloudListener()
        let job = Task { @MainActor in
            do {
                try Task.checkCancellation()
                if let notice, notice.isEnrollment, let frame = notice.frame {
                    guard invite.method == .qr else { throw APNSGatewayError.invalidQR }
                    try await enrollPushRequester(frame: frame, notice: notice, invite: invite, identity: identity)
                    return true
                }
                if notice == nil, invite.method == .qr, invite.supportsBilateralPush {
                    try await enrollPushMac(invite: invite, identity: identity)
                    return true
                }
                let channel = try await openRegistration(invite, notice, identity)
                defer { channel.close() }
                try Task.checkCancellation()
                registrationChannel = channel
                if notice != nil {
                    try await enrollRequester(over: channel, invite: invite, identity: identity)
                } else {
                    try await enrollMac(over: channel, invite: invite, identity: identity)
                }
                return true
            } catch {
                if registrationGeneration == current {
                    registrationError = error.localizedDescription
                }
                return false
            }
        }
        registrationJob = job
        let success = await withTaskCancellationHandler { await job.value } onCancel: {
            job.cancel()
            Task { @MainActor [weak self] in
                guard let self, registrationGeneration == current else { return }
                cancelKeyRegistration()
            }
        }
        guard registrationGeneration == current else { return false }
        registrationExpiry?.cancel()
        registrationExpiry = nil
        registrationDeadline = nil
        registrationJob = nil
        registrationChannel = nil
        registrationBusy = false
        joiningRegistration = false
        registrationComplete = success
        armCloudListener()
        return success
    }

    private func enrollPushRequester(frame: String, notice: KeyExchangeNotice, invite: KeyExchangeInvite,
                                     identity: PairingIdentity) async throws {
        guard invite.supportsBilateralPush, let local = pushRegistration else { throw APNSGatewayError.invalidToken }
        let attempt = notice.attempt
        let hello = try identity.openEnrollment(frame, context: invite.encryptionContext(attempt: attempt, reply: false))
        let peer = try APNSGateway.enrollmentReply(to: hello, identity: identity, invite: invite, attempt: attempt,
                                                  macToken: local.token, environment: local.environment, bilateral: true)
        GuestDiagnostics.record("push.enrollment.hello.verified")
        if invite.isCombined {
            try await confirmPushRegistration(invite, attempt: attempt, requester: peer.peerCode)
            guard invite.matchesRegistration(try currentPushRegistration()) else { throw APNSGatewayError.wrongDevice }
        }
        let answer = try identity.sealEnrollment(peer.message, to: peer.peerCode,
                                                 context: invite.encryptionContext(attempt: attempt, reply: true))
        let request = try APNSGateway.bilateralReplyRequest(answer, session: attempt, expires: invite.expires,
                                                            route: peer.route, identity: identity, enrollmentPeer: peer.peerCode)
        try commitRegistration(peer.route, code: peer.peerCode, identity: identity, invitation: invite, name: peer.name)
        lastEnrollmentReply = (invite, notice, peer.route.peerFingerprint, request)
        GuestDiagnostics.record("push.enrollment.reply.submitting")
        try await sendRegistrationPush(request)
        GuestDiagnostics.record("push.enrollment.reply.accepted")
    }

    private func enrollPushMac(invite: KeyExchangeInvite, identity: PairingIdentity) async throws {
        guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
        let attempt = UUID()
        let hello = try APNSGateway.enrollmentHello(identity: identity, invite: invite, attempt: attempt, local: local, topic: role.pushTopic)
        let frame = try identity.sealEnrollment(hello, to: invite.ownerCode,
                                                context: invite.encryptionContext(attempt: attempt, reply: false))
        let request = try KeyExchangeBridge.request(invite: invite, attempt: attempt, op: "enroll", identity: nil, frame: frame)
        let (replies, received) = AsyncThrowingStream<RegisteredPushPeer, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pendingPushEnrollment = .init(invite: invite, attempt: attempt, local: local, reply: received)
        defer {
            received.finish()
            if pendingPushEnrollment?.attempt == attempt { pendingPushEnrollment = nil }
        }
        GuestDiagnostics.record("push.enrollment.hello.submitting")
        try await sendRegistrationPush(request)
        GuestDiagnostics.record("push.enrollment.hello.accepted")
        if invite.isCombined {
            try await confirmPushRegistration(invite, attempt: attempt, requester: identity.pairingCode)
        }
        for try await peer in replies {
            try Task.checkCancellation()
            guard pushRegistration?.token == local.token, pushRegistration?.environment == local.environment else {
                throw APNSGatewayError.invalidToken
            }
            try commitRegistration(peer.route, code: invite.ownerCode, identity: identity, invitation: invite, name: peer.name)
            GuestDiagnostics.record("push.enrollment.peer.stored")
            return
        }
        throw CancellationError()
    }

    func receiveBilateralRegistration(_ info: [AnyHashable: Any]) async -> Bool {
        guard isConnectionRouteEnabled(.apns), let pending = pendingPushEnrollment, let identity,
              info["kind"] as? String == "enrollment-reply", let session = info["session"] as? String,
              UUID(uuidString: session) == pending.attempt, let frame = info["s"] as? String,
              let response = try? identity.openEnrollment(frame, context: pending.invite.encryptionContext(attempt: pending.attempt, reply: true))
        else { return false }
        let peer: RegisteredPushPeer
        do {
            peer = try APNSGateway.registeredPeer(from: response, identity: identity, invite: pending.invite,
                                                  attempt: pending.attempt, local: pending.local)
        } catch let error as JIKAProtocolVersion.Failure {
            pending.reply.finish(throwing: error)
            return true
        } catch { return false }
        guard case .enqueued = pending.reply.yield(peer) else { return false }
        GuestDiagnostics.record("push.enrollment.reply.verified")
        pending.reply.finish()
        return true
    }

    private func enrollRequester(over channel: any RegistrationChannel, invite: KeyExchangeInvite,
                             identity: PairingIdentity) async throws {
        let hello = try await channel.receive()
        if invite.method == .code {
            let requester = try APNSGateway.enrollmentRequester(in: hello, identity: identity, invite: invite, attempt: channel.attempt)
            try await confirmRegistration(over: channel, invite: invite, requester: requester, identity: identity)
        }
        guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
        let reply = try APNSGateway.enrollmentReply(to: hello, identity: identity, invite: invite, attempt: channel.attempt,
                                                    macToken: local.token, environment: local.environment, bilateral: true)
        try await channel.send(reply.message)
        guard try await channel.receive() == "register.accept" else { throw APNSGatewayError.invalidResponse }
        try Task.checkCancellation()
        try commitRegistration(reply.route, code: reply.peerCode, identity: identity, invitation: invite, name: reply.name)
        try await channel.send("register.stored")
        guard try await channel.receive() == "register.done" else { throw APNSGatewayError.invalidResponse }
    }

    private func enrollMac(over channel: any RegistrationChannel, invite: KeyExchangeInvite,
                           identity: PairingIdentity) async throws {
        guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
        try await channel.send(APNSGateway.enrollmentHello(identity: identity, invite: invite, attempt: channel.attempt,
                                                           local: local, topic: role.pushTopic))
        if invite.method == .code {
            try await confirmRegistration(over: channel, invite: invite, requester: identity.pairingCode, identity: identity)
        }
        let response = try await channel.receive()
        let peer = try APNSGateway.registeredPeer(from: response, identity: identity, invite: invite, attempt: channel.attempt, local: local)
        try await channel.send("register.accept")
        guard try await channel.receive() == "register.stored" else { throw APNSGatewayError.invalidResponse }
        try Task.checkCancellation()
        guard pushRegistration?.token == local.token, pushRegistration?.environment == local.environment else {
            throw APNSGatewayError.invalidToken
        }
        try commitRegistration(peer.route, code: invite.ownerCode, identity: identity, invitation: invite, name: peer.name)
        try await channel.send("register.done")
    }

    private func currentPushRegistration() throws -> APNSGateway.LocalRegistration {
        guard isConnectionRouteEnabled(.apns), let pushRegistration else { throw APNSGatewayError.invalidToken }
        return pushRegistration
    }

    // A combined QR is also a shareable code. Scanning it alone must not
    // authorize an unattended pairing via its alternative push ticket.
    private func confirmPushRegistration(_ invite: KeyExchangeInvite, attempt: UUID, requester: String) async throws {
        try Task.checkCancellation()
        let check = try RegistrationFingerprintCheck(invite: invite, attempt: attempt, requesterCode: requester)
        let current = registrationGeneration
        defer { if registrationGeneration == current { registrationFingerprintCheck = nil } }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            registrationApproval = continuation
            registrationFingerprintCheck = check
        }
        try Task.checkCancellation()
        guard current == registrationGeneration, Date.now < invite.expires else { throw CancellationError() }
    }

    func confirmRegistrationFingerprint(_ id: UUID) {
        guard var check = registrationFingerprintCheck, check.id == id, let approval = registrationApproval else { return }
        check.approved = true
        registrationFingerprintCheck = check
        registrationApproval = nil
        approval.resume()
    }

    private func confirmRegistration(over channel: any RegistrationChannel, invite: KeyExchangeInvite,
                                     requester: String, identity: PairingIdentity) async throws {
        try Task.checkCancellation()
        let check = try RegistrationFingerprintCheck(invite: invite, attempt: channel.attempt, requesterCode: requester)
        let peer = identity.pairingCode == requester ? invite.ownerCode : requester
        let current = registrationGeneration
        let acknowledged = "register.confirmation.seen"
        // The ordered channel delivers each proof before its receipt. Only this method sends frames.
        let remoteProof = Task { @MainActor in
            try check.verify(await channel.receive(), by: peer)
        }
        let remoteReceipt = Task { @MainActor in
            do {
                try await remoteProof.value
                // A peer who approved first can still cancel while our confirmation is on screen.
                guard try await channel.receive() == acknowledged else { throw APNSGatewayError.invalidResponse }
            } catch {
                if registrationGeneration == current {
                    registrationApproval?.resume(throwing: error)
                    registrationApproval = nil
                }
                throw error
            }
        }
        defer {
            remoteProof.cancel()
            remoteReceipt.cancel()
            if registrationGeneration == current { registrationFingerprintCheck = nil }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            registrationApproval = continuation
            registrationFingerprintCheck = check
        }
        try Task.checkCancellation()
        try await channel.send(check.approval(by: identity))
        try await remoteProof.value
        try await channel.send(acknowledged)
        try await remoteReceipt.value
        try Task.checkCancellation()
    }

    private func commitRegistration(_ route: APNSRoute, code: String, identity: PairingIdentity,
                                    invitation: KeyExchangeInvite, name: String? = nil) throws {
        guard isConnectionRouteEnabled(.apns) else { throw CancellationError() }
        guard invitation.expires > .now else { throw APNSGatewayError.expired }
        let direction = try route.direction
        let previous = try pushRouteStore.route(for: route.peerFingerprint, direction: direction)
        try pushRouteStore.save(route)
        do {
            try identity.pairByInvitation(with: code, revision: invitation.id)
        } catch {
            if let previous { try pushRouteStore.save(previous) }
            else { try pushRouteStore.remove(for: route.peerFingerprint, direction: direction) }
            throw error
        }
        peerFingerprint = identity.peerFingerprint
        republishPersonalRegistration()
        if let name { cloudPreferences.set(name, forKey: role.devicePreferencesKey + ".deviceName." + route.peerFingerprint) }
        #if os(macOS)
        if direction == .incoming { addToDeviceList([route.peerFingerprint]) }
        if let name { rememberTerminalDeviceName(name, for: route.peerFingerprint) }
        #endif
        reloadSignalSettings()
        error = nil
    }

    func makePhonePushPairingQR() {
        guard role == .phone, canSetUpPush, let identity else { return }
        do {
            guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
            pushPairingQR = try APNSGateway.phoneQR(identity: identity, token: local.token, environment: local.environment)
            pushStatus = L("pairing.scan.on.destination.mac")
        } catch {
            clearPushPairingQR()
            pushStatus = error.localizedDescription
        }
    }

    func acceptPushPairingQR(_ value: String) {
        guard canSetUpPush, let identity else { return }
        do {
            guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
            let result: APNSPairingResult
            if role == .mac {
                result = try APNSGateway.acceptPhoneQR(value, identity: identity, token: local.token,
                                                       environment: local.environment, gatewayURL: APNSGateway.serviceURL(for: local.environment))
            } else {
                result = try APNSGateway.acceptMacQR(value, identity: identity, token: local.token, environment: local.environment)
            }
            // A valid route alone never authorizes an incoming session. Pairing must also succeed.
            try identity.pair(with: result.peerCode)
            peerFingerprint = identity.peerFingerprint
            // If Keychain is unavailable, the public-key registration is still usable for manual exchange.
            try pushRouteStore.save(result.route)
            #if os(macOS)
            addToDeviceList([result.route.peerFingerprint])
            #endif
            reloadSignalSettings()
            error = nil
            pushPairingQR = result.replyQR
            pushStatus = role == .mac ? L("pairing.scan.reply.on.iphone") :
                L("pairing.mac.completed")
            pauseCloudListener()
            armCloudListener()
        } catch {
            clearPushPairingQR()
            pushStatus = error.localizedDescription
        }
    }

    private func hasPairingGrant(for fingerprint: String, direction: APNSRoute.Direction) throws -> Bool {
        guard let route = try pushRouteStore.route(for: fingerprint, direction: direction) else { return false }
        return route.learnedOnConnection != true
    }

    private func storedPushRoute(to fingerprint: String, direction: APNSRoute.Direction) throws -> APNSRoute? {
        guard isConnectionRouteEnabled(.apns), registeredPeerFingerprints.contains(fingerprint) else { return nil }
        guard let route = try pushRouteStore.route(for: fingerprint, direction: direction) else { return nil }
        guard route.peerFingerprint == fingerprint, try route.direction == direction else { throw APNSGatewayError.wrongDevice }
        if direction == .incoming {
            guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
            guard route.matchesLocal(token: local.token, environment: local.environment) else { throw APNSGatewayError.wrongDevice }
        }
        return route
    }

    private func pushRoute(to fingerprint: String, direction: APNSRoute.Direction) throws -> APNSRoute {
        guard let route = try storedPushRoute(to: fingerprint, direction: direction) else { throw APNSGatewayError.unpaired }
        return route
    }

    private func usableOutgoingPushRoute(to fingerprint: String) throws -> APNSRoute {
        let route = try pushRoute(to: fingerprint, direction: .outgoing)
        guard route.usesBilateralPush else { throw APNSGatewayError.requiresReregistration }
        guard let registration = pushRegistration else { throw APNSGatewayError.invalidToken }
        guard route.matchesLocal(token: registration.token, environment: registration.environment) else {
            throw APNSGatewayError.wrongDevice
        }
        return route
    }

    enum OutgoingSignalingMethod: Equatable {
        case push, cloud, signaling, local(LocalDirectRoute)

        var localRoute: LocalDirectRoute? {
            if case .local(let route) = self { return route }
            return nil
        }
    }

    func preferredOutgoingSignaling(for fingerprint: String, usableOnly: Bool = false) -> OutgoingSignalingMethod? {
        if canConnectUsingServer(to: fingerprint) { return .signaling }
        guard !isConnectionRouteEnabled(.signaling) || (signalSettingsError == nil && signalBook.destinations[fingerprint] == nil)
        else { return nil }
        if let route = preferredAppleRoute(for: fingerprint) { return route }
        guard !usableOnly else { return nil }
        // When this is the only configured route, let the push UI explain
        // a stale token or old registration instead of hiding the device.
        do {
            return try storedPushRoute(to: fingerprint, direction: .outgoing) != nil ? .push : nil
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Only routes usable by this specific outgoing pairing can receive a fallback.
    func preferredAppleRoute(for fingerprint: String) -> OutgoingSignalingMethod? {
        guard canInitiateConnection(to: fingerprint) else { return nil }
        if canConnectUsingPersonalCloud(to: fingerprint) { return .cloud }
        return (try? usableOutgoingPushRoute(to: fingerprint)) != nil ? .push : nil
    }

    /// Local configuration for this particular peer, not a probe of the peer's presence.
    func routeState(_ route: ConnectionRoute, for fingerprint: String, incoming: Bool = false,
                    localRoutes: [LocalDirectRoute] = []) -> PeerRouteState {
        guard isConnectionRouteEnabled(route) else { return .off }
        switch route {
        case .apns:
            let direction: APNSRoute.Direction = incoming ? .incoming : .outgoing
            do {
                guard let route = try pushRouteStore.route(for: fingerprint, direction: direction),
                      route.peerFingerprint == fingerprint, try route.direction == direction else { return .notSetUp }
                guard route.usesBilateralPush else { return .needsUpdate }
                guard let local = pushRegistration else { return .waitingForToken }
                return route.matchesLocal(token: local.token, environment: local.environment) ? .configured : .needsUpdate
            } catch { return .unavailable }
        case .signaling:
            guard signalSettingsError == nil else { return .unavailable }
            #if os(macOS)
            if incoming {
                guard signalBook.receiver != nil else { return .off }
                guard (try? checkLocalReception(for: fingerprint)) != nil,
                      !(signalBook.usesOfficial && signalBook.activeCard(for: fingerprint) != nil) else { return .notSetUp }
                switch signalStatus {
                case .failed, .retrying: return .unavailable
                case .connecting, .partial: return .checking
                case .off, .noPeers: return .notSetUp
                case .listening: return .configured
                }
            }
            #endif
            return canConnectUsingServer(to: fingerprint) ? .configured : .notSetUp
        case .icloud:
            let known = incoming ? personalDevices.contains { $0.id == fingerprint } : canConnectUsingPersonalCloud(to: fingerprint)
            return known ? .configured : .notListed
        case .lan:
            if localRoutes.contains(.sameNetwork) { return .allowed }
            if !LANConnectionRules.load(from: cloudPreferences).hasActiveRules { return .needsNetwork }
            return incoming ? .notDetected : .checkOnConnect
        case .hotspot:
            if incoming { return .enabled }
            return localRoutes.contains(.hotspot) ? .allowed : .notDetected
        case .guest:
            return .off
        }
    }

    func inactiveRouteLabel(for fingerprint: String) -> String {
        switch routeState(.apns, for: fingerprint) {
        case .notSetUp: L("peer.routes.push.not.set")
        case .needsUpdate: L("peer.routes.push.stale")
        case .waitingForToken: L("peer.routes.push.waiting")
        default: L("peer.routes.none")
        }
    }

    func canConnectUsingPush(to fingerprint: String) -> Bool {
        (try? pushRoute(to: fingerprint, direction: .outgoing)) != nil
    }

    func connectUsingPush(to fingerprint: String, startedAt: ContinuousClock.Instant = .now,
                          retryIntervals: [Duration] = [], fallbackFrom: LocalDirectRoute? = nil,
                          afterMissingServerReceipt: Bool = false) async {
        guard isConnectionRouteEnabled(.apns), !isGuestTerminal, let identity, phase == .idle || phase == .ended else { return }
        if phase == .ended { await reset() }
        guard isConnectionRouteEnabled(.apns), canChangeCloudConnection else { return }
        let attempt = generation
        let progressID = pushProgress.begin(.outgoing)
        activePushProgressID = progressID
        var failedStage = PushProgressStage.Failure.route
        do {
            let route = try usableOutgoingPushRoute(to: fingerprint)
            if let destination = APNSGateway.diagnosticDestinationID(for: route, identity: identity) {
                pushProgress.recordDestination(destination, for: progressID)
            }
            if let outgoingPeerFingerprint {
                guard outgoingPeerFingerprint == fingerprint else { throw APNSGatewayError.wrongDevice }
            } else {
                try identity.selectPeer(fingerprint: fingerprint)
            }
            peerFingerprint = fingerprint
            pauseCloudListener()
            pushBusy = true
            registeredConnectionRoute = .apns
            connectionProgress = ConnectionProgress(method: .push, usesSTUN: useSTUN, fallbackFrom: fallbackFrom,
                                                    afterMissingServerReceipt: afterMissingServerReceipt, turn: turnFallback)
            pushConnectStartedAt = startedAt
            pushStatus = L("connection.progress.preparing")
            await prepareOffer()
            guard attempt == generation else { return }
            guard phase == .awaitingAnswer, let expires = manualOfferDeadline, let offerID else {
                pushProgress.record(.failed(.prepareOffer), for: progressID)
                pushStatus = error ?? L("exchange.offer.creation.failed")
                pushBusy = false
                connectionProgress = nil
                return
            }
            guard attempt == generation, phase == .awaitingAnswer, !Task.isCancelled else { return }
            failedStage = .sendOffer
            let sent = ContinuousClock.now
            awaitingBilateralAnswer = true
            pushSentAt = sent
            let signal = outbound
            pushStatus = L("connection.progress.sending.request")
            advanceConnectionProgress(to: .sendingOffer)
            pushProgress.record(.sendingPushOffer, for: progressID)
            GuestDiagnostics.record("push.offer.send session=\(offerID) attempt=\(progressID)")
            try await sendRegisteredOffer(signal, expires: expires, route: route, identity: identity, progressID: progressID)
            guard attempt == generation else { return }
            GuestDiagnostics.record("push.offer.accepted durationMs=\(Self.elapsedPushMS(since: sent))")
            if phase == .awaitingAnswer {
                pushProgress.record(.waitingForAnswer, for: progressID)
                pushStatus = L("connection.progress.waiting.for.mac")
                advanceConnectionProgress(to: .waitingForAnswer)
                if !retryIntervals.isEmpty {
                    pushOfferRetries = Task { [weak self] in
                        for interval in retryIntervals {
                            do { try await Task.sleep(for: interval) } catch { return }
                            guard let self, !Task.isCancelled, self.generation == attempt,
                                  self.phase == .awaitingAnswer, self.offerID == offerID,
                                  expires > .now, self.registeredPeerFingerprints.contains(fingerprint) else { return }
                            GuestDiagnostics.record("push.offer.retry")
                            do { try await self.sendRegisteredOffer(signal, expires: expires, route: route, identity: identity, progressID: progressID) }
                            catch {
                                if Task.isCancelled { return }
                                // An earlier send can still receive an Answer.
                                GuestDiagnostics.record("push.offer.retry-failed")
                            }
                        }
                    }
                }
            }
        } catch {
            guard attempt == generation, phase == .idle || phase == .awaitingAnswer else { return }
            pushProgress.record(error is CancellationError ? .cancelled : .failed(failedStage), for: progressID)
            pushStatus = error.localizedDescription
            pushBusy = false
            await actionFailed(error, beganConnection: phase == .awaitingAnswer)
        }
    }

    private func sendRegisteredOffer(_ signal: String, expires: Date, route: APNSRoute, identity: PairingIdentity, progressID: UUID) async throws {
        guard isConnectionRouteEnabled(.apns) else { throw CancellationError() }
        let receipt = try await sendPushSignal(signal, expires, route, identity)
        pushProgress.recordDeliveryID(receipt, for: progressID)
    }

    /// Only registered keys with current QR routes can start a session or hand off their previous one.
    func receivePushSignal(_ signal: String, receivedAt: Date = .now) async -> Bool {
        guard isConnectionRouteEnabled(.apns), role == .mac, !isGuestTerminal else { return false }
        let progressID = pushProgress.begin(.incoming, at: receivedAt)
        return await processPushOffer(signal, receivedAt: receivedAt, progressID: progressID)
    }

    func matchesOutgoingPush(session: UUID) -> Bool {
        usesPushSignaling && outgoingPeerFingerprint != nil && offerID == session
    }

    func canRejectIncomingPushOffer(matching signal: String) -> Bool {
        guard let exchange = incomingPushExchange, exchange.generation == generation, usesPushSignaling,
              !isConnectingToPeer, phase == .preparingAnswer || phase == .connecting || phase == .connected else { return false }
        return exchange.matchesNotificationSignal(signal)
    }

    private func declinedPushOffers(at now: Date) -> [String: Date] {
        let stored = cloudPreferences.dictionary(forKey: Self.declinedPushOffersKey) as? [String: Date] ?? [:]
        let current = stored.filter { $0.value > now }
        if current.count != stored.count { cloudPreferences.set(current, forKey: Self.declinedPushOffersKey) }
        return current
    }

    func rejectIncomingPushOffer(matching signal: String) async {
        guard isConnectionRouteEnabled(.apns), role == .mac, !isGuestTerminal, signal.utf8.count <= 4096,
              signal.hasPrefix("PLS1.") else { return }
        let now = Date.now
        let digest = IncomingPushExchange.digest(signal).base64EncodedString()
        // A notification action can precede the AppKit receive callback or device token registration.
        // Only the exact encrypted envelope is declined; a new Offer from the same peer is independent.
        var declined = declinedPushOffers(at: now)
        if declined[digest] == nil, declined.count >= 64, let oldest = declined.min(by: { $0.value < $1.value }) {
            declined.removeValue(forKey: oldest.key)
        }
        declined[digest] = now.addingTimeInterval(330)
        cloudPreferences.set(declined, forKey: Self.declinedPushOffersKey)
        for pending in pushOffersAwaitingRegistration where pending.signal == signal {
            pushProgress.record(.cancelled, for: pending.progressID)
        }
        pushOffersAwaitingRegistration.removeAll { $0.signal == signal }
        #if os(macOS)
        if let session = incomingPushSession(matching: signal) {
            await session.reset()
            releaseIncomingRegisteredSession(session)
            return
        }
        #endif
        if canRejectIncomingPushOffer(matching: signal) { await reset() }
    }

    private func processPushOffer(_ signal: String, receivedAt: Date, progressID: UUID) async -> Bool {
        guard isConnectionRouteEnabled(.apns) else { return false }
        guard signal.utf8.count <= 4096, signal.hasPrefix("PLS1.") else {
            pushProgress.record(.failed(.invalidOffer), for: progressID)
            GuestDiagnostics.record("push.offer.invalid-envelope")
            return false
        }
        let digest = IncomingPushExchange.digest(signal)
        guard declinedPushOffers(at: .now)[digest.base64EncodedString()] == nil else {
            pushProgress.record(.cancelled, for: progressID)
            return false
        }
        guard canSetUpPush else {
            let sessionBusy = outgoingPeerFingerprint != nil || (phase != .idle && phase != .ended)
            pushProgress.record(.failed(sessionBusy ? .activeSession : .busySetup), for: progressID)
            GuestDiagnostics.record("push.offer.busy phase=\(phase) outgoing=\(outgoingPeerFingerprint != nil)" +
                                    " registration=\(registrationBusy) push=\(pushBusy) cloud=\(cloudBusy)" +
                                    " pairing=\(personalPairing != nil) discovery=\(personalDiscoveryBusy)")
            return false
        }
        guard let localIdentity = identity else {
            pushProgress.record(.failed(.identity), for: progressID)
            GuestDiagnostics.record("push.offer.identity-unavailable")
            return false
        }
        #if os(macOS)
        let identity = concurrentRegisteredReception ? localIdentity.makeSessionIdentity(isolatingSelection: true) : localIdentity
        #else
        let identity = localIdentity
        #endif
        // macOS can deliver a notification before returning the current device token on launch.
        // Keep a few bounded envelopes in memory and authenticate them after registration completes.
        guard pushRegistration != nil else {
            GuestDiagnostics.record("push.offer.waiting-for-token")
            if pushOffersAwaitingRegistration.contains(where: { $0.signal == signal }) {
                pushProgress.record(.failed(.duplicatePending), for: progressID)
            } else {
                pushProgress.record(.waitingForToken, for: progressID)
                if pushOffersAwaitingRegistration.count == 4 {
                    let excess = pushOffersAwaitingRegistration.removeFirst()
                    pushProgress.record(.failed(.offerLimit), for: excess.progressID)
                }
                pushOffersAwaitingRegistration.append((signal, receivedAt, progressID))
            }
            return false
        }
        let eligible = Set(registeredPeerFingerprints.filter { (try? pushRoute(to: $0, direction: .incoming)) != nil })
        guard !eligible.isEmpty else {
            pushProgress.record(.failed(.route), for: progressID)
            GuestDiagnostics.record("push.offer.no-eligible-route")
            return false
        }
        let offer: PairingIdentity.VerifiedOffer
        do {
            offer = try identity.readOffer(signal, allowedFingerprints: eligible)
        } catch let rejection as PairingIdentity.ProtocolRejection {
            // Reply only to the registered route belonging to the authenticated signer.
            pushProgress.record(.failed(.protocolVersion), for: progressID)
            error = rejection.localizedDescription
            incomingProtocolIssue = (rejection.fingerprint, rejection.localizedDescription)
            pushStatus = error
            do {
                let route = try pushRoute(to: rejection.fingerprint, direction: .incoming)
                try await sendPushAnswer(rejection.token, rejection.id, rejection.deadline, route, identity)
            } catch {
                GuestDiagnostics.record("push.protocol-rejection.delivery-failed")
            }
            return false
        } catch {
            switch error {
            case PairingError.expired:
                GuestDiagnostics.record("push.offer.expired")
                pushProgress.record(.failed(.expiredOffer), for: progressID)
            case PairingError.replay:
                GuestDiagnostics.record("push.offer.replay")
                pushProgress.record(.failed(.replay), for: progressID)
            case PairingError.offerLimit:
                GuestDiagnostics.record("push.offer.limit")
                pushProgress.record(.failed(.offerLimit), for: progressID)
            default:
                GuestDiagnostics.record("push.offer.verification-failed")
                pushProgress.record(.failed(.verifyOffer), for: progressID)
            }
            return false
        }
        guard let fingerprint = identity.peerFingerprint else {
            pushProgress.record(.failed(.verifyOffer), for: progressID)
            GuestDiagnostics.record("push.offer.peer-unavailable")
            return false
        }
        let route: APNSRoute
        do {
            route = try pushRoute(to: fingerprint, direction: .incoming)
            guard route.usesBilateralPush else { throw APNSGatewayError.requiresReregistration }
        } catch {
            pushStatus = error.localizedDescription
            pushProgress.record(.failed(.route), for: progressID)
            return false
        }
        #if os(macOS)
        if concurrentRegisteredReception {
            switch reserveIncomingRegisteredSession(for: fingerprint, identity: identity, offer: offer, via: .apns) {
            case .success(let session):
                return await session.answerRegisteredPushOffer(offer, from: fingerprint, identity: identity, route: route,
                                                               receivedAt: receivedAt, digest: digest, progressID: progressID)
            case .failure(let reason):
                pushProgress.record(.failed(reason == .endedByHost ? .connectionEnded : .activeSession), for: progressID)
                do {
                    let rejection = try identity.makeConnectionRejection(id: offer.id, deadline: offer.deadline, reason: reason)
                    try await sendPushAnswer(rejection, offer.id, offer.deadline, route, identity)
                    GuestDiagnostics.record("push.offer.rejection-sent session=\(offer.id)")
                } catch {
                    GuestDiagnostics.record("push.offer.rejection-failed session=\(offer.id)")
                }
                return false
            }
        }
        #endif
        return await answerRegisteredPushOffer(offer, from: fingerprint, identity: identity, route: route,
                                               receivedAt: receivedAt, digest: digest, progressID: progressID)
    }

    private func answerRegisteredPushOffer(_ offer: PairingIdentity.VerifiedOffer, from fingerprint: String,
                                           identity: PairingIdentity, route: APNSRoute, receivedAt: Date, digest: Data,
                                           progressID: UUID) async -> Bool {
        if phase == .ended {
            generation = UUID()
            clearConnectionDetails()
            phase = .idle
        }
        let attempt = generation
        activePushProgressID = progressID
        pushProgress.record(.offerVerified, for: progressID)
        pauseCloudListener()
        registeredConnectionRoute = .apns
        pushBusy = true
        incomingPushExchange = IncomingPushExchange(id: offer.id, peerFingerprint: fingerprint, receivedAt: receivedAt,
                                                    generation: attempt, signalDigest: digest)
        if incomingPeerFingerprint != nil {
            incomingPushDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, offer.deadline.timeIntervalSinceNow))) }
                catch { return }
                guard let self, self.generation == attempt,
                      self.phase == .preparingAnswer || self.phase == .connecting else { return }
                await self.reset()
            }
        }
        pushStatus = L("connection.response.preparing")
        GuestDiagnostics.record("push.offer.verified session=\(offer.id) attempt=\(progressID)")
        let verified = ContinuousClock.now
        do {
            try await answerVerifiedOffer(sdp: offer.sdp, id: offer.id, identity: identity, stun: configuredSTUN(),
                                          authenticatedPeer: fingerprint)
            guard attempt == generation, isConnectionRouteEnabled(.apns) else { return false }
            guard phase == .connecting else {
                pushProgress.record(.cancelled, for: progressID)
                incomingPushExchange?.answer = .cancelled(at: .now)
                return false
            }
            GuestDiagnostics.record("push.answer.prepared durationMs=\(Self.elapsedPushMS(since: verified))")
            pushStatus = L("connection.progress.sending.response")
            let sentAt = Date.now
            pushProgress.record(.sendingAnswer, for: progressID, at: sentAt)
            incomingPushExchange?.answer = .sending(sentAt)
            try await sendPushAnswer(outbound, offer.id, offer.deadline, route, identity)
            guard attempt == generation else { return false }
            let acceptedAt = Date.now
            pushProgress.record(.pushAnswerAccepted, for: progressID, at: acceptedAt)
            incomingPushExchange?.answer = .accepted(sentAt: sentAt, acceptedAt: acceptedAt)
            GuestDiagnostics.record("push.answer.apns-accepted")
            pushStatus = nil
            pushBusy = false
            #if os(macOS)
            finishTURNControlReply()
            #endif
            return true
        } catch {
            guard attempt == generation else { return false }
            if case .sending(let sentAt) = incomingPushExchange?.answer {
                pushProgress.record(.failed(.forwardAnswer), for: progressID)
                GuestDiagnostics.record("push.answer.forward-failed")
                incomingPushExchange?.answer = .failed(sentAt: sentAt, at: .now, message: error.localizedDescription)
            } else {
                pushProgress.record(.failed(.prepareAnswer), for: progressID)
                GuestDiagnostics.record("push.answer.preparation-failed")
                incomingPushExchange?.answer = .preparationFailed(at: .now, message: error.localizedDescription)
            }
            pushBusy = false
            pushStatus = error.localizedDescription
            // The peer can receive and apply the Answer before the POST response reaches this Mac.
            if phase == .connected { return true }
            await actionFailed(error, beganConnection: phase != .idle && phase != .ended)
            armCloudListener()
            return false
        }
    }

    private static func elapsedPushMS(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now).components
        return Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }

    private func recordVerifiedPushAnswer() {
        pushProgress.record(.answerVerified, for: activePushProgressID)
        guard let sent = pushSentAt, let start = pushConnectStartedAt else { return }
        let milliseconds = Self.elapsedPushMS(since: sent)
        let total = Self.elapsedPushMS(since: start)
        pushSentAt = nil
        pushConnectStartedAt = nil
        pushBusy = false
        pushStatus = nil
        GuestDiagnostics.record("push.answer.notification-verified durationMs=\(milliseconds)")
        GuestDiagnostics.record("push.connect.verified durationMs=\(total)")
    }
}

// MARK: - Terminal notifications on registered devices
#if os(iOS)
extension SessionModel {
    enum AlertTabState: Equatable {
        case connecting, waitingForPermission, denied, needsCatalog, missing, ready
    }

    func alertTabState(_ tab: UUID) -> AlertTabState {
        guard phase == .connected else { return .connecting }
        guard terminalChannelReady, receivedTerminalPermission else { return .waitingForPermission }
        guard remoteTerminalAllowed, supportsTerminalAlerts, !isGuestTerminal, isConnectingToPeer else { return .denied }
        guard remoteTerminalTabsAvailable else { return .needsCatalog }
        return remoteTerminalTabs.contains(where: { $0.id == tab }) ? .ready : .missing
    }

    func requestAlertTabs() {
        guard !isGuestTerminal, terminalChannelReady, remoteTerminalAllowed, supportsTerminalAlerts else { return }
        enqueue(.requestAlertTabs)
    }

    func openAlertTab(_ tab: UUID) -> Bool {
        guard alertTabState(tab) == .ready else { return false }
        closeSecondaryTerminal()
        preferredTerminalTabOnReconnect = nil
        selectRemoteTerminalTab(tab)
        return selectedRemoteTerminalTabID == tab
    }

    private func alertPreferenceKey(for peer: String) -> String? {
        identity?.browserDataStoreIdentifier(for: peer).map(TerminalPreviewKeyStore.preferenceKey(for:))
    }

    private func alertSubscription(for peer: String) -> UUID? {
        guard let key = alertPreferenceKey(for: peer), let value = cloudPreferences.string(forKey: key) else { return nil }
        return UUID(uuidString: value)
    }

    func verifiedTerminalAlert(signal: String, kind: String) -> APNSGateway.TerminalAlert? {
        guard isConnectionRouteEnabled(.apns), let identity,
              let notice = try? APNSGateway.readTerminalAlert(signal: signal, kind: kind, identity: identity),
              hasCurrentSubscription(for: notice) else { return nil }
        return notice
    }

    func hasCurrentSubscription(for notice: APNSGateway.TerminalAlert) -> Bool {
        isConnectionRouteEnabled(.apns) && alertSubscription(for: notice.sender) == notice.subscription
    }

    private func refreshTerminalAlerts() {
        guard supportsTerminalAlerts, let peer = outgoingPeerFingerprint else { return }
        // APNs may rotate the token while a previous grant is in transit.
        guard pendingAlertUpdate == nil else {
            refreshAlertRegistrationAfterSave = true
            return
        }
        let subscription = alertSubscription(for: peer)
        terminalAlertsEnabled = subscription != nil
        if subscription != nil, pushRegistration != nil, isConnectionRouteEnabled(.apns) {
            setTerminalAlerts(true)
        }
    }

    func setTerminalAlerts(_ enabled: Bool) {
        guard supportsTerminalAlerts, terminalChannelReady, !isGuestTerminal,
              pendingAlertUpdate == nil, let peer = outgoingPeerFingerprint,
              peerPublicKeys?.fingerprint == peer, let identity, let preference = alertPreferenceKey(for: peer) else { return }
        let existing = alertSubscription(for: peer)
        let subscription = enabled ? (existing ?? UUID()) : nil
        var proof: APNSGateway.Envelope?
        if let subscription {
            guard let registration = pushRegistration, isConnectionRouteEnabled(.apns) else {
                terminalAlertError = L("terminal.alerts.registration")
                return
            }
            // Refresh the signed public key even for subscriptions made before
            // previews existed. A missing Keychain item never blocks a basic alert.
            let previewKey = identity.registeredPushSigningKey(for: peer)
                .flatMap { try? APNSGateway.decodeBase64URL($0) }
                .flatMap { TerminalPreviewKeyStore.prepare(subscription: subscription, verifier: $0)?.publicKey }
            if existing == nil, previewKey != nil { uncommittedPreview = subscription }
            guard let grant = try? APNSGateway.terminalGrant(identity: identity, mac: peer, local: registration,
                                                             subscription: subscription, previewKey: previewKey,
                                                             notificationActions: true) else {
                discardPendingPreview()
                terminalAlertError = L("terminal.alerts.registration")
                return
            }
            proof = grant
        }
        let request = UUID()
        terminalAlertError = nil
        pendingAlertUpdate = request
        pendingSubscription = subscription
        pendingAlertPreference = preference
        enqueue(.alertSubscription(id: request, grant: proof))
        alertUpdateTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.finishAlertUpdate(id: request, accepted: false)
        }
    }

    private func finishAlertUpdate(id: UUID, accepted: Bool) {
        guard id == pendingAlertUpdate else { return }
        defer {
            alertUpdateTimeout?.cancel()
            alertUpdateTimeout = nil
            pendingAlertUpdate = nil
            pendingSubscription = nil
            pendingAlertPreference = nil
            if refreshAlertRegistrationAfterSave {
                refreshAlertRegistrationAfterSave = false
                refreshTerminalAlerts()
            }
        }
        // Never carry an acknowledgement from a retired pairing over to a replacement.
        guard accepted, let peer = outgoingPeerFingerprint, let key = alertPreferenceKey(for: peer),
              key == pendingAlertPreference else {
            discardPendingPreview()
            terminalAlertError = L("terminal.alerts.failed")
            return
        }
        uncommittedPreview = nil
        if pendingSubscription == nil, let id = alertSubscription(for: peer) { TerminalPreviewKeyStore.remove(id) }
        cloudPreferences.set(pendingSubscription?.uuidString, forKey: key)
        terminalAlertsEnabled = pendingSubscription != nil
    }

    private func discardPendingPreview() {
        if let id = uncommittedPreview { TerminalPreviewKeyStore.remove(id) }
        uncommittedPreview = nil
    }

    private func resetTerminalAlerts() {
        discardPendingPreview()
        terminalAlertMessage = nil
        alertUpdateTimeout?.cancel()
        alertUpdateTimeout = nil
        refreshAlertRegistrationAfterSave = false
        pendingAlertUpdate = nil
        pendingSubscription = nil
        pendingAlertPreference = nil
        terminalAlertError = nil
        supportsTerminalAlerts = false
        terminalAlertsEnabled = false
    }
}
#elseif os(macOS)
extension SessionModel {
    private func saveTerminalSubscription(_ proof: APNSGateway.Envelope?) -> Bool {
        guard let peer = registeredScreenPeer, let identity else { return false }
        if let proof {
            guard isConnectionRouteEnabled(.apns),
                  let caps = try? APNSGateway.notificationCapabilities(proof, identity: identity, phone: peer),
                  caps.actions || (allowRemoteTerminal && receiverServices(for: peer).terminalEnabled) else { return false }
        }
        return updateReceiverDevice(peer) { device in
            // A new subscription does not grant itself the host's send permission.
            // Preserve pre-existing subscriptions and choices across token refreshes.
            if device.terminalNotificationsEnabled == nil {
                device.terminalNotificationsEnabled = device.terminalAlertGrant != nil
            }
            device.terminalAlertGrant = proof
        }
    }

    @discardableResult
    func setReceiverTerminalNotifications(_ enabled: Bool, for peer: String) -> Bool {
        guard terminalPerson(for: peer)?.devices.contains(where: { $0.id == peer && $0.isListed == true }) == true else { return false }
        return updateReceiverDevice(peer) { $0.terminalNotificationsEnabled = enabled }
    }

    var canReceiveLiveTerminalAlert: Bool { canReceiveLiveNotice && remoteTerminalAllowed }

    var canReceiveLiveNotice: Bool {
        guard !isGuestTerminal, isConnectingToPeer, phase == .connected, terminalChannelReady,
              let peer = peerPublicKeys?.fingerprint,
              peer == (outgoingPeerFingerprint ?? peerFingerprint),
              registeredPeerFingerprints.contains(peer) else { return false }
        return onLiveTerminalAlert != nil
    }

    /// A tap may fetch the catalog, but must never start a new shell or connection.
    func requestLiveAlertCatalog() {
        guard canReceiveLiveTerminalAlert else { return }
        enqueue(.requestAlertTabs)
    }

    enum TerminalNotificationRoute: Equatable {
        case phone(APNSGateway.Envelope, previewRegistered: Bool = false)
        case mac(channel: UUID)
    }

    /// Device consent is independent of terminal permissions. Check access to
    /// the chosen tool, and require the recipient to advertise non-tab actions.
    func terminalNotificationRoute(for peer: String, action: NotificationDestination? = nil) -> TerminalNotificationRoute? {
        guard !isGuestTerminal, registeredPeerFingerprints.contains(peer),
              let device = terminalPerson(for: peer)?.devices.first(where: { $0.id == peer }),
              device.isListed == true, device.receivesTerminalNotifications else { return nil }
        switch action {
        case nil: guard receiverServices(for: peer).terminalEnabled else { return nil }
        case .home: break
        case .screen: guard receiverServices(for: peer).screenEnabled else { return nil }
        case .files: guard sharedFolders(for: peer).contains(where: { $0.access != .off }) else { return nil }
        case .browser: guard browserAllowed(for: peer), action?.isValid == true else { return nil }
        }
        let incoming = incomingRegisteredSession(for: peer) ?? self
        if incoming.registeredScreenPeer == peer, incoming.terminalChannelReady, incoming.acceptsLiveTerminalAlerts,
           (action == nil ? incoming.allowRemoteTerminal : incoming.acceptsNotificationActions) {
            return .mac(channel: incoming.liveAlertChannel)
        }
        guard let grant = device.terminalAlertGrant, isConnectionRouteEnabled(.apns), let identity,
              let caps = try? APNSGateway.notificationCapabilities(grant, identity: identity, phone: peer),
              action == nil || caps.actions else { return nil }
        return .phone(grant, previewRegistered: caps.preview)
    }

    private func notificationRoutes(action: NotificationDestination? = nil) -> [String: TerminalNotificationRoute] {
        var result: [String: TerminalNotificationRoute] = [:]
        for device in deviceListPeople.flatMap(\.devices) where device.receivesTerminalNotifications {
            result[device.id] = terminalNotificationRoute(for: device.id, action: action)
        }
        return result
    }

    private func sendLiveAlert(_ notice: TerminalNotice, peer: String, channel: UUID) -> Bool {
        guard terminalNotificationRoute(for: peer, action: notice.action) == .mac(channel: channel) else { return false }
        let session = incomingRegisteredSession(for: peer) ?? self
        session.enqueue(.liveAlert(notice))
        return session.terminalChannelReady
    }

    private func acceptsNotice(_ notice: TerminalNotice, automatic: Bool) -> Bool {
        guard !isGuestTerminal, notice.isValid else { return false }
        if notice.action != nil { return !automatic }
        guard let tab = notice.tab, let terminal = localTerminals.first(where: { $0.id == tab }), terminal.canNotify else { return false }
        return !automatic || (terminal.notificationsEnabled && terminal.programStatus == notice.status)
    }

    private func phoneRequest(_ notice: TerminalNotice, peer: String, proof: APNSGateway.Envelope) -> URLRequest? {
        guard let identity, case .phone(let current, _) = terminalNotificationRoute(for: peer, action: notice.action),
              current == proof else { return nil }
        return try? APNSGateway.terminalAlertRequest(tab: notice.tab, status: notice.status, phone: peer,
                                                    grant: proof, identity: identity, message: notice.message, action: notice.action)
    }

    private func scheduleTerminalAlert(for tab: UUID, status: TerminalProgramStatus) {
        terminalAlertSender.cancel(tab: tab)
        let notice = TerminalNotice(tab: tab, status: status)
        guard acceptsNotice(notice, automatic: true) else { return }
        // Snapshot the audience at the event, then check authorization again at delivery.
        // Never replay a missed event to a Mac that subsequently (re)connected.
        let routes = notificationRoutes()
        terminalAlertSender.scheduleOnMacs(tab: tab, status: status) { [weak self] in
            guard let self, self.acceptsNotice(notice, automatic: true) else { return }
            for (peer, route) in routes {
                if case .mac(let channel) = route {
                    _ = self.sendLiveAlert(notice, peer: peer, channel: channel)
                }
            }
            try await self.onLocalTerminalAlert?(notice)
        }
        for (peer, route) in routes {
            guard case .phone(let proof, _) = route else { continue }
            terminalAlertSender.schedule(tab: tab, phone: peer, status: status) { [weak self] in
                guard let self, self.acceptsNotice(notice, automatic: true) else { return nil }
                return self.phoneRequest(notice, peer: peer, proof: proof)
            }
        }
    }

    /// Manual notifications are explicit one-offs. A named destination can only narrow
    /// the enabled audience, and never silently falls back to another destination.
    func notifyTerminalOnce(_ notice: TerminalNotice, target: String?,
                            check: @escaping @MainActor () throws -> Void = {}) async throws -> Int {
        try Task.checkCancellation()
        try check()
        guard acceptsNotice(notice, automatic: false) else { throw MCPFailure("The source tab is unavailable.") }
        let routes = notificationRoutes(action: notice.action).filter { target == nil || target == $0.key }
        // Screen, file and browser requests can only be opened by a remote viewer.
        let includeLocal = target == nil && (notice.action == nil || notice.action == .home)
        if !includeLocal && routes.isEmpty {
            throw MCPFailure("No matching device can open this notification. Check access, notification settings, app version and connection.")
        }
        var deliveries: [Task<Void, Error>] = []
        if includeLocal {
            deliveries.append(Task { @MainActor in
                try check()
                guard self.acceptsNotice(notice, automatic: false), let post = self.onLocalTerminalAlert else {
                    throw MCPFailure("Local terminal notifications are unavailable.")
                }
                try await post(notice)
            })
        }
        for (peer, route) in routes {
            deliveries.append(Task { @MainActor in
                try check()
                guard self.acceptsNotice(notice, automatic: false) else { throw MCPFailure(L("command.revoked")) }
                switch route {
                case let .mac(channel):
                    guard self.sendLiveAlert(notice, peer: peer, channel: channel) else { throw MCPFailure(L("command.revoked")) }
                case let .phone(proof, _):
                    guard let request = self.phoneRequest(notice, peer: peer, proof: proof) else {
                        throw MCPFailure(L("command.revoked"))
                    }
                    try await self.terminalAlertSender.sendOnce(tab: notice.tab, phone: peer, request: request)
                }
            })
        }
        var failures = [Error]()
        for delivery in deliveries {
            if case .failure(let error) = await delivery.result { failures.append(error) }
        }
        if let first = failures.first {
            throw MCPFailure("Queued \(deliveries.count - failures.count) of \(deliveries.count) notifications. \(first.localizedDescription)")
        }
        return deliveries.count
    }
}
#endif

// MARK: - Initial registration over an exchange server

extension SessionModel {
    var canRegisterByHandshake: Bool {
        canStartRegistration && registrationInvite == nil && isConnectionRouteEnabled(.signaling) &&
            identity != nil && signalSettingsError == nil
    }

    /// Selecting Custom immediately stops access to the JIKA server, including
    /// while the URL field is still empty. Never guess between mixed old settings.
    func selectExchangeServer(_ choice: ExchangeServerChoice) throws {
        try updateSignalSettings { book in
            book.selection = choice
            book.allowOfficial = choice == .jika
        }
    }

    /// The same URL is used to issue and accept invitations. An optional
    /// listener pass belongs exclusively to this Mac's room on this URL.
    func saveCustomExchangeServer(_ endpoint: URL, pass: String? = nil) throws {
        guard try SignalingServer.endpoint(endpoint.absoluteString) == endpoint,
              endpoint != SignalingServer.official else { throw SignalingProblem.address }
        let verifiedPass = try SignalingServer.validatedPass(pass, for: endpoint)
        guard role == .mac || verifiedPass == nil else { throw SignalingProblem.pass }
        try updateSignalSettings { book in
            book.selection = .custom
            book.allowOfficial = false
            book.registrationServer = endpoint
            if role == .mac { book.host = SignalingHost(endpoint: endpoint, pass: verifiedPass) }
        }
    }

    /// Refresh only the direction already authorized. Older APNs pairings
    /// identify that direction by the existing grant instead of a role.
    private func canRefreshHandshakePush(_ invite: HandshakeInvite, peer: String, hosting: Bool,
                                         identity: PairingIdentity) throws -> Bool {
        guard invite.push != nil, registrationPushDestination != nil else { return false }
        if !hosting {
            guard signalEndpoint(for: peer) == invite.card.endpoint else { return false }
            if invite.card.endpoint != SignalingServer.official {
                guard signalBook.activeCard(for: peer)?.card.room == invite.card.room else { return false }
            }
        }
        if let existing = try identity.handshakeDirection(for: peer) {
            return existing == (hosting ? .incoming : .outgoing)
        }
        return try hasPairingGrant(for: peer, direction: hosting ? .incoming : .outgoing)
    }

    /// Reading a QR must never change global settings or contact a new URL.
    /// A client confirms the reviewed endpoint separately before opening a socket.
    func previewHandshake(_ code: String, reviewDifferentServer: Bool = false) throws -> HandshakeInvite {
        guard canRegisterByHandshake, let identity else { throw HandshakeIssue.disabled }
        let invite = try HandshakeInvite(code: code)
        guard invite.card.fingerprint != identity.fingerprint else { throw PairingError.ownCode }
        guard reviewDifferentServer || invite.card.endpoint == signalBook.enrollmentEndpoint else { throw HandshakeIssue.differentServer }
        let peer = invite.card.fingerprint
        if try identity.registeredPeerDataStoreIdentifiers()[peer] != nil,
           try !canRefreshHandshakePush(invite, peer: peer, hosting: false, identity: identity) {
            throw HandshakeIssue.existing
        }
        return invite
    }

    func joinHandshake(_ code: String, pass: String? = nil, reviewedEndpoint: URL? = nil) throws -> HandshakeRegistration {
        let invite = try previewHandshake(code, reviewDifferentServer: reviewedEndpoint != nil)
        if let reviewedEndpoint, invite.card.endpoint != reviewedEndpoint { throw HandshakeIssue.differentServer }
        guard let identity else { throw PairingError.missingPeer }
        let url = invite.card.endpoint
        let host = try SignalingHost(endpoint: url, pass: SignalingServer.validatedPass(pass, for: url))
        cancelKeyRegistration()
        let registration = try HandshakeRegistration(model: self, identity: identity, invitation: invite, server: host)
        handshakeRegistration = registration
        registration.start()
        return registration
    }

    #if os(macOS)
    func issueHandshake(method: KeyRegistrationMethod = .qr) throws -> HandshakeRegistration {
        guard canRegisterByHandshake, role == .mac, concurrentRegisteredReception,
              let identity, let server = signalBook.receiver else { throw HandshakeIssue.disabled }
        try SignalingServer.checkTestNetwork(server.endpoint)
        _ = try SignalingServer.validatedPass(server.pass, for: server.endpoint)
        // A private server already allows the Mac's stable room. An official
        // invitation gets a unique temporary room, unrelated to any other pair.
        let key = try server.endpoint == SignalingServer.official
            ? Curve25519.Signing.PrivateKey() : SignalingBook.hostKey(for: server.endpoint, identity: identity)
        let card = try SignalingCard(identity: identity, endpoint: server.endpoint, key: key)
        cancelKeyRegistration()
        let invite = try HandshakeInvite.issue(identity: identity, card: card, push: registrationPushDestination, method: method)
        let registration = try HandshakeRegistration(model: self, identity: identity, invitation: invite,
                                                  server: server, listeningKey: key)
        handshakeRegistration = registration
        registration.start()
        refreshSignalReception()
        return registration
    }
    #endif

    func isHandshakeAllowed(_ session: HandshakeRegistration) -> Bool {
        guard handshakeRegistration === session, isConnectionRouteEnabled(.signaling), signalSettingsError == nil,
              session.server.endpoint == session.invitation.card.endpoint else { return false }
        if let local = session.localPush {
            guard let current = registrationPushDestination,
                  current.token == local.token, current.environment == local.environment, current.topic == local.topic else { return false }
        }
        return session.hosting ? signalBook.receiver == session.server : signalBook.enrollmentEndpoint == session.selectedEndpoint
    }

    func commitHandshake(_ session: HandshakeRegistration, peerCode: String, grant: APNSGateway.Envelope? = nil) throws {
        guard isHandshakeAllowed(session), let identity, let revision = session.approvedRevision, session.invitation.expires > Date(),
              try SignalingBook.load(identity) == signalBook else { throw HandshakeIssue.cancelled }
        let fingerprint = try PairingIdentity.fingerprint(forPairingCode: peerCode)
        let previousID = try identity.registeredPeerDataStoreIdentifiers()[fingerprint]
        guard previousID == session.initialRegistrations[fingerprint] else { throw HandshakeIssue.cancelled }
        guard (grant != nil) == session.setsUpPush else { throw HandshakeIssue.invalid }
        var trustDirection: PairingIdentity.HandshakeDirection? = session.hosting ? .incoming : .outgoing
        if previousID != nil {
            trustDirection = try identity.handshakeDirection(for: fingerprint)
            // An interrupted final reply can leave just the Mac registered.
            // A push refresh otherwise needs the same peer, direction and server.
            if !(session.hosting && trustDirection == .incoming) {
                guard grant != nil, try canRefreshHandshakePush(session.invitation, peer: fingerprint,
                                                               hosting: session.hosting, identity: identity) else {
                    throw HandshakeIssue.existing
                }
            }
        }
        let direction: APNSRoute.Direction = session.hosting ? .incoming : .outgoing
        var prior: APNSRoute?
        if let grant {
            guard let local = session.localPush, let ticket = session.invitation.push else { throw HandshakeIssue.disabled }
            let route = try APNSGateway.handshakeRoute(grant: grant, identity: identity, peerCode: peerCode,
                                                       invitation: ticket, local: local, hosting: session.hosting)
            guard try route.direction == direction else { throw APNSGatewayError.wrongDevice }
            prior = try pushRouteStore.route(for: fingerprint, direction: direction)
            try pushRouteStore.save(route)
        }
        var paired = false
        do {
            try identity.pairByInvitation(with: peerCode, revision: revision, direction: trustDirection)
            paired = true
            let perMac = session.server.endpoint != session.selectedEndpoint
            if previousID == nil && !session.hosting && (perMac || session.server.endpoint != SignalingServer.official) {
                guard let registration = try identity.registeredPeerDataStoreIdentifiers()[fingerprint] else {
                    throw PairingError.missingPeer
                }
                // The temporary official invitation room is never reused for a connection.
                let card: SignalingCard
                if session.server.endpoint == SignalingServer.official {
                    let key = try identity.signalPair(peer: fingerprint, host: false).roomKey()
                    card = try SignalingCard(fingerprint: fingerprint, endpoint: SignalingServer.official, key: key)
                } else {
                    card = session.invitation.card
                }
                let saved = SignalingDestination(card: card, registration: registration, pass: session.server.pass,
                                                  invitationOverride: perMac ? true : nil)
                signalBook = try SignalingBook.update(identity) { $0.destinations[fingerprint] = saved }
            }
        } catch {
            if grant != nil {
                if let prior { try? pushRouteStore.save(prior) }
                else { try? pushRouteStore.remove(for: fingerprint, direction: direction) }
            }
            if paired && previousID == nil { try identity.forgetPeer(fingerprint, announceToAccount: false) }
            throw error
        }
        peerFingerprint = identity.peerFingerprint
        republishPersonalRegistration()
        #if os(macOS)
        if session.hosting { addToDeviceList([fingerprint]) }
        #endif
        error = nil
    }

    func endHandshake(_ registration: HandshakeRegistration) {
        guard handshakeRegistration === registration else { return }
        handshakeRegistration = nil
        if registration.state == .complete { registrationComplete = true }
        reloadSignalSettings()
        armCloudListener()
    }
}

// MARK: - Registered signaling servers

extension SessionModel {
    private func reloadSignalSettings() {
        guard outgoingPeerFingerprint == nil, incomingPeerFingerprint == nil, !isGuestTerminal else { return }
        defer {
            if let session = handshakeRegistration, !isHandshakeAllowed(session) { session.cancel() }
            #if os(macOS)
            refreshSignalReception()
            #endif
        }
        let enabled = isConnectionRouteEnabled(.signaling)
        #if os(macOS)
        if !enabled { sawDisabledExchange = true }
        #endif
        guard enabled, let identity else {
            if signalBook != SignalingBook() { signalBook = SignalingBook() }
            let failure = enabled ? identityError : nil
            if signalSettingsError != failure { signalSettingsError = failure }
            return
        }
        do {
            var loaded = try SignalingBook.load(identity)
            #if os(macOS)
            if role == .mac, let stopped = loaded.stoppedListening {
                // Preserve an old opt-out unless the user just switched the server back on.
                // Disable the route before clearing the old flag, even if the Keychain write fails.
                if stopped && !sawDisabledExchange {
                    ConnectionRoute.signaling.setEnabled(false, in: cloudPreferences)
                }
                loaded = try SignalingBook.update(identity) { $0.stoppedListening = nil }
                if !isConnectionRouteEnabled(.signaling) { loaded = SignalingBook() }
            }
            #endif
            if loaded != signalBook { signalBook = loaded }
            if signalSettingsError != nil { signalSettingsError = nil }
        } catch {
            signalBook = SignalingBook()
            signalSettingsError = error.localizedDescription
        }
    }

    private func updateSignalSettings(_ body: (inout SignalingBook) -> Void) throws {
        guard let identity, !isGuestTerminal, outgoingPeerFingerprint == nil, incomingPeerFingerprint == nil,
              isConnectionRouteEnabled(.signaling) else { throw PairingError.missingPeer }
        try SignalingBook.update(identity, body)
        reloadSignalSettings()
        NotificationCenter.default.post(name: .connectionRoutesChanged, object: cloudPreferences)
    }

    func previewSignalCard(_ code: String) throws -> SignalingCard {
        guard let identity, isConnectionRouteEnabled(.signaling) else { throw PairingError.missingPeer }
        let card = try SignalingCard.read(code, identity: identity).card
        guard card.endpoint != SignalingServer.official else { throw SignalingProblem.card }
        guard signalBook.acceptsCard(for: card.endpoint) else { throw HandshakeIssue.differentServer }
        guard !hasIncomingOnlyServerRegistration(card.fingerprint) else { throw PairingError.missingPeer }
        return card
    }

    private func hasIncomingOnlyServerRegistration(_ fingerprint: String) -> Bool {
        #if os(macOS)
        guard role == .mac else { return false }
        if personalDevices.contains(where: { $0.id == fingerprint && $0.kind == .mac }) {
            return !canInitiateConnection(to: fingerprint)
        }
        return hasIncomingOnlyRegistration(for: fingerprint)
        #else
        return false
        #endif
    }

    func saveSignalDestination(code: String, pass: String? = nil) throws {
        guard let identity else { throw PairingError.missingPeer }
        let (card, registration) = try SignalingCard.read(code, identity: identity)
        guard card.endpoint != SignalingServer.official else { throw SignalingProblem.card }
        guard signalBook.acceptsCard(for: card.endpoint) else { throw HandshakeIssue.differentServer }
        guard !hasIncomingOnlyServerRegistration(card.fingerprint) else { throw PairingError.missingPeer }
        let token = try SignalingServer.validatedPass(pass, for: card.endpoint)
        let entry = SignalingDestination(card: card, registration: registration, pass: token)
        try updateSignalSettings { $0.destinations[card.fingerprint] = entry }
    }

    func removeSignalDestination(_ fingerprint: String) throws {
        try updateSignalSettings { $0.destinations[fingerprint] = nil }
    }

    func signalEndpoint(for fingerprint: String) -> URL? {
        guard isConnectionRouteEnabled(.signaling), signalSettingsError == nil,
              !hasIncomingOnlyServerRegistration(fingerprint),
              let registration = identity?.browserDataStoreIdentifier(for: fingerprint) else { return nil }
        if let entry = signalBook.activeCard(for: fingerprint) {
            return entry.registration == registration ? entry.card.endpoint : nil
        }
        return signalBook.usesOfficial ? SignalingServer.official : nil
    }

    func signalDestination(for fingerprint: String) throws -> SignalingDestination {
        guard let identity, signalEndpoint(for: fingerprint) != nil else { throw PairingError.missingPeer }
        return try signalBook.destination(for: fingerprint, identity: identity)
    }

    func canConnectUsingServer(to fingerprint: String) -> Bool {
        signalEndpoint(for: fingerprint) != nil
    }

    /// Only a delivery failure before the first ACK or Answer can leave this
    /// route. The caller closes the old transport before making a fresh Offer.
    func connectUsingServer(_ destination: SignalingDestination, fallbackFrom: LocalDirectRoute? = nil,
                            canFallBack: @escaping @MainActor () -> Bool) async -> SignalingProblem? {
        let card = destination.card
        guard !Task.isCancelled, canChangeCloudConnection, !isGuestTerminal, let identity,
              outgoingPeerFingerprint == card.fingerprint, peerFingerprint == card.fingerprint,
              isConnectionRouteEnabled(.signaling) else { return nil }
        let attempt = generation
        registeredConnectionRoute = .signaling
        serverDestination = destination
        connectionProgress = ConnectionProgress(method: .signaling, usesSTUN: useSTUN, fallbackFrom: fallbackFrom,
                                                turn: turnFallback)
        func current() throws {
            try Task.checkCancellation()
            guard generation == attempt, isConnectionRouteEnabled(.signaling),
                  try SignalingBook.load(identity).permits(destination, identity: identity) else {
                throw CancellationError()
            }
        }
        do {
            try current()
            guard try SignalingServer.endpoint(card.endpoint.absoluteString) == card.endpoint else {
                throw SignalingProblem.address
            }
            try SignalingServer.checkTestNetwork(card.endpoint)
            let pass = try SignalingServer.validatedPass(destination.pass, for: card.endpoint)
            let key = try identity.signalPair(peer: card.fingerprint, host: false)
                .callerKey(endpoint: card.endpoint, room: card.room)
            let request = Task { @MainActor [weak self] in
                guard let self else { throw CancellationError() }
                try current()
                let stun = self.turnFallback == nil ? try self.configuredSTUN() : nil
                self.setConnectionDirection(outgoing: true)
                self.phase = .preparingOffer
                self.advanceConnectionProgress(to: .gathering)
                self.error = nil

                // Opening the socket starts TLS and the server challenge while
                // WebKit gathers. Only the explicitly selected endpoint is used.
                let socket = try SignalSocket(endpoint: card.endpoint, room: card.room, pass: pass, invite: card.invite)
                let timeout = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    socket.close()
                }
                defer { timeout.cancel(); socket.close() }
                // Bound only network waits, never ICE gathering. A server-only
                // client retains the normal 30-second exchange deadline.
                func receiptDeadline() -> Task<Void, Never> {
                    Task { @MainActor in
                        do {
                            try await Task.sleep(for: .seconds(3))
                            try current()
                        } catch { return }
                        guard !self.forceFullExchange, canFallBack() else { return }
                        socket.close()
                    }
                }
                try await withTaskCancellationHandler {
                    if self.turnFallback == nil { try await self.transport.prepareSignalOffer(stunURL: stun) }
                    try current()
                    let capable: Bool
                    do {
                        let deadline = receiptDeadline()
                        defer { deadline.cancel() }
                        capable = try await socket.negotiate()
                    } catch { throw SignalingProblem.transport(error) }
                    var incremental = capable && !self.forceFullExchange
                    while true {
                        try current()
                        self.usingIncrementalICE = incremental
                        let sdp = try await self.registeredOfferDescription {
                            try await self.transport.signalOffer(trickle: incremental, preferred: self.recentRouteHint?.localType)
                        }
                        try current()
                        guard self.phase == .preparingOffer else { throw CancellationError() }
                        let offer = try identity.makeOffer(sdp: sdp, to: card.fingerprint, replacing: self.replacingConnectionID)
                        self.offerID = offer.id
                        self.outbound = offer.token
                        self.phase = .awaitingAnswer
                        self.advanceConnectionProgress(to: .sendingOffer)
                        self.transport.recordConnectionDiagnostic("connection.signal.offer-prepared session=\(offer.id) trickle=\(incremental)")
                        let response: String
                        do {
                            let deadline = receiptDeadline()
                            defer { deadline.cancel() }
                            try await socket.offer(offer.token, key: key, trickle: incremental)
                            try current()
                            self.advanceConnectionProgress(to: .waitingForAnswer)
                            response = try await socket.nextAnswer {
                                deadline.cancel()
                                guard self.generation == attempt else { return }
                                self.advanceConnectionProgress(to: .acknowledged)
                                if incremental && self.retryConnection != nil {
                                    // The host opened the Offer but may fail before producing an Answer.
                                    self.scheduleFullRetry(after: .seconds(4), while: .awaitingAnswer)
                                }
                            }
                        } catch is SignalSocket.LegacyRequired where incremental {
                            // The server did not deliver the partial Offer. No second
                            // socket or PC is needed. Use a new UUID and fresh proof.
                            try current()
                            guard self.phase == .awaitingAnswer else { throw CancellationError() }
                            self.phase = .preparingOffer
                            self.advanceConnectionProgress(to: .gathering)
                            incremental = false
                            continue
                        } catch {
                            try current()
                            let failure = SignalingProblem.transport(error)
                            if incremental && self.connectionProgress?.stage == .acknowledged &&
                                (failure == .unavailable || failure == .timeout) && self.retryFullExchange() { return }
                            throw failure
                        }

                        try current()
                        guard self.phase == .awaitingAnswer else { return }
                        let remote = try identity.readAnswer(response, for: offer.id, updateSelection: false)
                        try await self.acceptVerifiedAnswer(remote, identity: identity, attempt: attempt)
                        try current()
                        if self.phase == .connecting { self.startServerICEDeadline() }
                        if incremental, let id = socket.challenge {
                            let keys = try identity.candidateExchange(session: offer.id, peer: card.fingerprint)
                            let stream = SignalSocket.ICE(socket: socket, id: id)
                            let reader = Task { @MainActor in await socket.readCandidates(into: stream) }
                            defer { reader.cancel(); stream.finish() }
                            try await self.transport.exchangeCandidates(stream, keys: keys)
                            self.transport.recordConnectionDiagnostic("connection.signal.candidates-complete")
                        }
                        return
                    }
                } onCancel: { Task { @MainActor in socket.close() } }
            }
            serverRequest = request
            defer { if generation == attempt { serverRequest = nil } }
            try await withTaskCancellationHandler {
                try await request.value
            } onCancel: { request.cancel() }
        } catch {
            guard attempt == generation, phase != .connected, phase != .ended else { return nil }
            if Task.isCancelled || error is CancellationError {
                await reset()
                return nil
            }
            if let refusal = error as? PairingIdentity.ConnectionRejectionReason { connectionRejectionReason = refusal }
            if let failure = error as? SignalingProblem, failure.allowsFallbackBeforeReceipt,
               !forceFullExchange, let progress = connectionProgress,
               progress.stage.rawValue < ConnectionProgress.Stage.acknowledged.rawValue,
               (try? current()) != nil, canFallBack() {
                return failure
            }
            if usingIncrementalICE && (phase == .connecting || phase == .preparingOffer),
               retryFullExchange() { return nil }
            await actionFailed(error, beganConnection: true)
        }
        return nil
    }

    @discardableResult
    private func retryFullExchange() -> Bool {
        guard !forceFullExchange, isConnectingToPeer, usingIncrementalICE || reducedPath != nil,
              phase == .connecting || phase == .preparingOffer ||
              (phase == .awaitingAnswer && usingIncrementalICE && connectionProgress?.stage == .acknowledged) else { return false }
        return restartExchange(turn: nil)
    }

    private func restartExchange(turn: TURNFallback?) -> Bool {
        guard let retryConnection, isConnectingToPeer else { return false }
        self.retryConnection = nil
        let previous = phase == .preparingOffer ? replacingConnectionID : offerID
        transport.recordConnectionDiagnostic(turn == nil ? "connection.signal.retry-full" : "connection.turn.retry")
        if cloudBusy { finishCloudExchange() }
        clearManualOfferExpiry()
        // Publish the next progress card before retiring this exchange.
        // The actual restart runs on the main actor after the previous task.
        retryConnection(previous, turn)
        phase = .ended
        return true
    }

    private func scheduleFullRetry(after delay: Duration, while waiting: Phase = .connecting) {
        localICEDeadline?.cancel()
        let attempt = generation
        localICEDeadline = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == attempt, self.phase == waiting else { return }
            self.retryFullExchange()
        }
    }

    private func startServerICEDeadline() {
        if isConnectingToPeer && usingIncrementalICE && retryConnection != nil {
            scheduleFullRetry(after: .seconds(3))
            return
        }
        localICEDeadline?.cancel()
        localICEDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(40)) } catch { return }
            guard let self, self.usesServerSignaling, self.phase == .connecting else { return }
            self.localICEDeadline = nil
            await self.actionFailed(CloudFailure(L("transport.exchange.timeout")), beganConnection: true)
        }
    }
}


#if os(macOS)
extension SessionModel {
    func setSignalStatus(_ value: SignalStatus) {
        if signalStatus != value { signalStatus = value }
    }

    func signalHostCard(for endpoint: URL) throws -> (card: SignalingCard, code: String) {
        guard endpoint != SignalingServer.official else { throw SignalingProblem.card }
        guard let identity, !isGuestTerminal, role == .mac, isConnectionRouteEnabled(.signaling),
              outgoingPeerFingerprint == nil, incomingPeerFingerprint == nil else { throw PairingError.missingPeer }
        let key = try SignalingBook.hostKey(for: endpoint, identity: identity)
        let card = try SignalingCard(identity: identity, endpoint: endpoint, key: key)
        return try (card, card.encode(by: identity))
    }

    /// Close the listener sockets without changing the saved server or connected data channels.
    func stopSignalReception() {
        signalService?.stop()
        signalService = nil
        setSignalStatus(.off)
    }

    func refreshSignalReception(force: Bool = false) {
        guard role == .mac, !isGuestTerminal, concurrentRegisteredReception,
              outgoingPeerFingerprint == nil, incomingPeerFingerprint == nil else { return }
        guard isConnectionRouteEnabled(.signaling), signalSettingsError == nil,
              let host = signalBook.receiver, let identity else {
            stopSignalReception()
            return
        }
        do {
            guard try SignalingServer.endpoint(host.endpoint.absoluteString) == host.endpoint else {
                throw SignalingProblem.address
            }
            _ = try SignalingServer.validatedPass(host.pass, for: host.endpoint)
            let automatic = host.endpoint == SignalingServer.official
            var plans: [String: MacSignalingService.Plan] = [:]
            let privateKey = automatic ? nil : try SignalingBook.hostKey(for: host.endpoint, identity: identity)
            try identity.forEachSignalSource(accepting: { fingerprint in
                // An outgoing-only registration grants no access in reverse.
                if automatic, signalBook.activeCard(for: fingerprint) != nil { return false }
                return (try? checkLocalReception(for: fingerprint)) != nil
            }) { fingerprint, registration, pair in
                let key = try privateKey ?? pair.roomKey()
                let room = SignalSocket.encode(key.publicKey.rawRepresentation)
                if plans[room] == nil {
                    let card = try SignalingCard(identity: identity, endpoint: host.endpoint, key: key)
                    plans[room] = .init(host: host, card: card, key: key)
                }
                let caller = try pair.callerKey(endpoint: host.endpoint, room: room)
                plans[room]?.peers[SignalSocket.encode(caller.publicKey.rawRepresentation)] =
                    .init(fingerprint: fingerprint, registration: registration)
            }
            if let session = handshakeRegistration, session.hosting, isHandshakeAllowed(session),
               let key = session.listeningKey {
                let card = session.invitation.card
                if plans[card.room] == nil { plans[card.room] = .init(host: host, card: card, key: key) }
                guard let plan = plans[card.room], plan.peers.count < PairingIdentity.maximumPeers else {
                    session.fail(PairingError.peerLimit)
                    return
                }
                plans[card.room]?.inviteKey = session.invitation.callerKey
            }
            guard !plans.isEmpty else {
                signalService?.stop()
                signalService = nil
                setSignalStatus(.noPeers)
                return
            }
            try SignalingServer.checkTestNetwork(host.endpoint)
            if signalService == nil { signalService = MacSignalingService(model: self) }
            signalService?.listen(plans, force: force)
        } catch {
            signalService?.stop()
            setSignalStatus(.failed(SignalingProblem.transport(error)))
            if let session = handshakeRegistration, session.hosting { session.fail(error) }
        }
    }

    func answerServerOffer(_ token: String, from peer: MacSignalingService.Peer,
                           stream: SignalSocket.ICE? = nil, acknowledge: MacSignalListener.Acknowledge) async throws -> String {
        let fingerprint = peer.fingerprint
        func current() throws {
            try Task.checkCancellation()
            guard role == .mac, concurrentRegisteredReception, !isGuestTerminal, signalBook.receiver != nil,
                  isConnectionRouteEnabled(.signaling),
                  identity?.browserDataStoreIdentifier(for: fingerprint) == peer.registration else {
                throw CancellationError()
            }
            try checkLocalReception(for: fingerprint)
        }
        try current()
        guard token.utf8.count <= 16 * 1024,
              let verifier = identity?.makeSessionIdentity(isolatingSelection: true) else { throw PairingError.invalidToken }
        let offer: PairingIdentity.VerifiedOffer
        do {
            offer = try verifier.readOffer(token, from: fingerprint)
        } catch let refusal as PairingIdentity.ProtocolRejection {
            incomingProtocolIssue = (fingerprint, refusal.localizedDescription)
            return refusal.token
        }
        try await acknowledge()
        try current()
        switch reserveIncomingRegisteredSession(for: fingerprint, identity: verifier, offer: offer, via: .signaling) {
        case .failure(let reason):
            return try verifier.makeConnectionRejection(id: offer.id, deadline: offer.deadline, reason: reason)
        case .success(let session):
            if incomingProtocolIssue?.peer == fingerprint { incomingProtocolIssue = nil }
            session.registeredConnectionRoute = .signaling
            session.incomingServerEndpoint = signalBook.receiver?.endpoint
            session.usingIncrementalICE = stream != nil
            if session.recentRouteHint?.route != .signaling || session.recentRouteHint?.endpoint != signalBook.receiver?.endpoint {
                session.recentRouteHint = nil
            }
            do {
                try await session.answerVerifiedOffer(sdp: offer.sdp, id: offer.id, identity: verifier,
                                                      stun: session.configuredSTUN(), authenticatedPeer: fingerprint)
                try current()
                guard incomingRegisteredSession(for: fingerprint) === session, session.phase == .connecting,
                      offer.deadline > Date(), session.outbound.utf8.count <= 16 * 1024 else { throw CancellationError() }
                if let stream {
                    let keys = try verifier.candidateExchange(session: offer.id, peer: fingerprint)
                    stream.run = { [weak session] stream in
                        try current()
                        guard let session, session.offerID == offer.id,
                              session.phase == .connecting || session.phase == .connected else { return }
                        try await session.transport.exchangeCandidates(stream, keys: keys)
                    }
                }
                if session.turnControlReply { session.finishTURNControlReply() }
                else { session.startServerICEDeadline() }
                return session.outbound
            } catch {
                if incomingRegisteredSession(for: fingerprint) === session { discardIncomingSession(session) }
                throw error
            }
        }
    }
}
#endif
