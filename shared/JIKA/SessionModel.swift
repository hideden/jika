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

struct ConnectionProgress: Equatable {
    enum Stage: Int {
        case preparing, gathering, sendingOffer, waitingForAnswer, receivedAnswer, connecting, connected
    }

    let method: SessionModel.OutgoingSignalingMethod
    let usesSTUN: Bool
    var stage: Stage = .preparing
}

@MainActor
final class SessionModel: ObservableObject {
    enum Role {
        case phone, mac

        var pushTopic: String { self == .mac ? APNSGateway.macTopic : APNSGateway.phoneTopic }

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
    let isGuestTerminal: Bool
    @Published private(set) var remoteTerminalAllowed = false
    @Published private(set) var remoteTerminalInputAllowed = false
    private var guestTerminalConsent = false
    private(set) var guestTerminalInputConsent = true
    var guestTerminalAllowed: Bool {
        isGuestTerminal && (isConnectingToPeer ? remoteTerminalAllowed : guestTerminalConsent)
    }

    @Published private(set) var phase = Phase.idle {
        didSet {
            if oldValue == .awaitingAnswer && phase != .awaitingAnswer {
                pushOfferRetries?.cancel()
                pushOfferRetries = nil
            }
            if phase == .ended || phase == .resetting {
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

    private func advanceConnectionProgress(to stage: ConnectionProgress.Stage) {
        // An Answer or an open data channel can arrive before an awaited send returns.
        guard let current = connectionProgress, stage.rawValue > current.stage.rawValue else { return }
        connectionProgress?.stage = stage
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
    @Published private(set) var cloudStatus: String?
    @Published private(set) var cloudListening = false
    @Published private(set) var cloudBusy = false
    @Published private(set) var pushStatus: String?
    @Published private(set) var pushPairingQR: String?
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
    private(set) var usesPushSignaling = false
    private var pushRegistration: (token: String, environment: String)?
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
    private var registrationGeneration = UUID()
    private var pushOffersAwaitingRegistration: [(signal: String, receivedAt: Date, progressID: UUID)] = []
    private static let declinedPushOffersKey = "push.declinedOfferDigests.v1"
    private var pushSentAt: ContinuousClock.Instant?
    private var pushConnectStartedAt: ContinuousClock.Instant?
    private var awaitingBilateralAnswer = false
    private var pushOfferRetries: Task<Void, Never>?
    private var pushRouteStore: any PushRouteStorage = APNSRouteStore()
    typealias SendPushSignal = @MainActor (String, Date, APNSRoute, PairingIdentity) async throws -> Void
    private var sendPushSignal: @MainActor (String, Date, APNSRoute, PairingIdentity) async throws -> String? = { signal, expires, route, identity in
        try await APNSGateway.sendReportingDelivery(signal, expires: expires, route: route, identity: identity)
    }
    typealias SendRegisteredAnswer = @MainActor (String, UUID, Date, APNSRoute, PairingIdentity) async throws -> Void
    private var sendPushAnswer: SendRegisteredAnswer = { signal, id, expires, route, identity in
        try await APNSGateway.sendBilateralAnswer(signal, session: id, expires: expires, route: route, identity: identity)
    }
    @Published private(set) var cloudInvitation: CKShare?
    @Published private(set) var cloudSharingBusy = false
    @Published private(set) var cloudSharingStatus: String?
    @Published private(set) var cloudPairingFingerprint: String?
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
    @Published var stunAddress = "stun:stun.cloudflare.com:3478"
    @Published private(set) var terminalState = TerminalState.idle
    @Published private(set) var remoteTerminalAppearance: TerminalAppearance?
    @Published private(set) var registeredScreen: GuestConnectionModel?
    #if os(iOS)
    let screenThumbnail = ScreenThumbnailStore()
    #endif
    @Published private var remoteScreenGrant: UUID?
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
    @Published private(set) var remoteTabCreationError: String?
    @Published private(set) var remoteTabClosureError: String?
    @Published private var tabsAwaitingClosure: Set<UUID> = []
    @Published private var tabCreationRequest: UUID?
    @Published private var remoteAllowsTabCreation = false
    private var selectCreatedTabOnReply = false
    private var tabCreationTimeout: Task<Void, Never>?
    private static let maxCatalogTabs = 4096
    @Published private(set) var remoteTerminalTabsAvailable = false
    @Published private(set) var remoteTerminalTabs: [TerminalTabInfo] = []
    @Published private(set) var selectedRemoteTerminalTabID: UUID?
    var preferredTerminalTabOnReconnect: UUID?
    var pendingTerminalReturn: PeerToolReturnPermission?
    @Published private(set) var authorizedTerminalReturn: PeerToolReturnPermission?
    var onConnectionInterrupted: (() -> Void)?
    var onTerminalChannelClosed: (() -> Void)?
    let terminalDisplay = TerminalDisplay()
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
            listed.sharesAppleAccount = listed.devices.contains { confirmedOwnTerminalDevices.contains($0.id) }
            return listed.devices.isEmpty ? nil : listed
        }
    }
    private weak var deviceListOwner: SessionModel?
    @Published private(set) var remoteTerminalPreference = false
    @Published private(set) var allowRemoteTerminal = false
    private(set) var allowRemoteTerminalInput = false
    @Published private(set) var remoteTerminalAttached = false
    private lazy var terminalPeopleStore = TerminalPeopleStore(preferences: cloudPreferences)
    private var confirmedOwnTerminalDevices: Set<String> = []
    private var authenticatedIncomingTerminalPeer: String?
    private enum IncomingCloudAccount {
        case unrelated, checking, bound, revoked
    }
    private var incomingCloudAccount = IncomingCloudAccount.unrelated
    private var localTerminals: [LocalTerminalSession] = []
    private var workspaceHasCapacity = true
    private var attachedLocalTerminal: LocalTerminalSession?
    private let terminalProfiles: TerminalProfileStore
    private var terminalProfileChanges: AnyCancellable?
    private var localTerminalShareID: UUID?
    private var remoteRequestedTerminalTabs = false
    private var lastPublishedTerminalTabs: [TerminalTabInfo]?
    private var snapshotTask: Task<Void, Never>?
    private var duringSnapshot = Data()
    #endif

    private var identity: PairingIdentity?
    private let identityProvider: @MainActor () throws -> PairingIdentity
    private let outgoingPeerFingerprint: String?
    private var offerID: UUID?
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
    private var terminalID: UUID?
    private var remoteTerminalRequested = false
    private var remoteTerminalGrid = (columns: 80, rows: 24)
    private var pendingRemoteTerminalTabs: [TerminalTabInfo] = []
    private var pendingRemoteTerminalTabIDs: Set<UUID> = []
    private var outbox = [TerminalFrame]()
    private var queuedBytes = 0
    private var writer: Task<Void, Never>?
    private var openTimeout: Task<Void, Never>?
    private let injectedCloudStore: (any CloudSignalStore)?
    private var incomingStoreFactory: (@MainActor (CloudSignalLocation?) -> any CloudSignalStore)?
    private var sharedWithdrawalStore: (any SharedPairingWithdrawalStore)?
    private var sharedWithdrawalTasks: [Task<Void, Never>] = []
    private let cloudPreferences: UserDefaults
    private var cloudLocationKey: String { "cloudConnection.v1.\(role == .mac ? "mac" : "phone")" }
    private var cloudCleanupKey: String { cloudLocationKey + ".pendingKeyCleanup" }
    private var cloudSharePeersKey: String { cloudLocationKey + ".verifiedSharePeers" }
    @Published private var sharedCloudLocation: CloudSignalLocation?
    private var cloudPairingDraft: CloudPairingExchange.PendingKey?
    private var cloudKeyCleanup: Task<Void, Never>?
    private let cloudPollInterval: Duration?
    private var automaticCloudListeningEnabled = false
    private var cloudListeners: [Task<Void, Never>] = []
    private var listeningPeers: [CloudSignalLocation?: Set<String>] = [:]
    private var listenerIssues: [CloudSignalLocation?: String] = [:]
    private var cloudExchange: Task<Void, Never>?
    private var cloudDeadline: Task<Void, Never>?
    private var cloudRecord: (store: any CloudSignalStore, pair: String, id: UUID)?
    private struct IncomingMailbox: Hashable {
        let location: CloudSignalLocation?
        let pair: String
    }
    private var lastSeenCloudOffers: [IncomingMailbox: UUID] = [:]

    init(role: Role = .current, identityProvider: @escaping @MainActor () throws -> PairingIdentity = { try PairingIdentity() },
         cloudStore: (any CloudSignalStore)? = nil, cloudPollInterval: Duration? = nil,
         cloudPreferences: UserDefaults = .standard,
         personalDirectoryFactory: @escaping @MainActor () -> any PersonalDeviceDirectoryStore = { CloudPersonalDeviceDirectory() },
         incomingStoreFactory: (@MainActor (CloudSignalLocation?) -> any CloudSignalStore)? = nil,
         sharedWithdrawalStore: (any SharedPairingWithdrawalStore)? = nil,
         outgoingPeerFingerprint: String? = nil, terminalProfiles: TerminalProfileStore? = nil,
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
        injectedCloudStore = cloudStore
        self.incomingStoreFactory = incomingStoreFactory
        self.sharedWithdrawalStore = sharedWithdrawalStore ?? (cloudStore == nil ? CloudSharedPairingWithdrawals() : nil)
        self.cloudPreferences = cloudPreferences
        self.cloudPollInterval = cloudPollInterval
        personalDiscovery = PersonalDiscoveryState(factory: personalDirectoryFactory, pollInterval: cloudPollInterval)
        if let openRegistration { self.openRegistration = openRegistration }
        if outgoingPeerFingerprint == nil, let storedLocation = cloudPreferences.data(forKey: cloudLocationKey) {
            sharedCloudLocation = try? JSONDecoder().decode(CloudSignalLocation.self, from: storedLocation)
        }
        transport.onEvent = { [weak self] event in self?.receive(event) }
        transport.onPeerDisplayName = { [weak self] name in self?.receiveDisplayName(name) }
        transport.onRegisteredScreenRequested = { [weak self] id, grant, preference in
            self?.receiveScreenRequest(id, grant: grant, preference: preference)
        }
        transport.onRegisteredScreenGrant = { [weak self] grant in
            guard let self, self.phase == .connected, self.isConnectingToPeer, !self.isGuestTerminal else { return }
            if let pending = self.pendingScreenReturn {
                self.pendingScreenReturn = nil
                if grant != nil, pending.isCurrent { self.authorizedScreenReturn = pending }
            }
            if grant == nil, self.authorizedScreenReturn != nil { self.authorizedScreenReturn = nil }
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
        if outgoingPeerFingerprint == nil {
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
                    self.stopSharedWithdrawalSync()
                    self.lastSeenCloudOffers.removeAll()
                    self.personalAccountDidChange()
                    #if os(macOS)
                    self.revokeTerminalAccountProof()
                    #endif
                    self.knownOutgoingCloudLocations = []
                    self.cloudPreferences.removeObject(forKey: self.cloudLocationKey + ".outgoingMacShares")
                    self.cloudPreferences.removeObject(forKey: self.cloudLocationKey)
                    self.sharedCloudLocation = nil
                    self.cloudInvitation = nil
                    self.cloudSharingStatus = nil
                    self.clearCloudPairingDraft()
                    self.armCloudListener()
                    self.refreshSharedWithdrawalSync()
                }
        }
        loadIdentity()
        if cloudStore == nil { retryCloudKeyCleanup() }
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
        for listener in cloudListeners { listener.cancel() }
        for task in sharedWithdrawalTasks { task.cancel() }
        cloudKeyCleanup?.cancel()
        manualOfferExpiry?.cancel()
    }

    private static let waitingForCloudOfferStatus = L("接続要求を待っています")

    var cloudListenerIssue: String? {
        cloudListening && cloudStatus != Self.waitingForCloudOfferStatus ? cloudStatus : nil
    }

    var statusText: String {
        switch phase {
        case .idle:              return peerFingerprint == nil ? L("端末の登録待ち") : L("接続待ち")
        case .preparingOffer:    return L("接続を準備しています")
        case .awaitingAnswer:    return L("Mac の応答を待っています")
        case .preparingAnswer:   return L("接続の応答を準備しています")
        case .connecting:       return L("Mac と接続中")
        case .connected:        return L("接続中")
        case .ended:            return L("接続終了")
        case .resetting:        return L("終了中")
        }
    }

    func loadIdentity() {
        guard phase == .idle else { return }
        pauseCloudListener()
        defer { armCloudListener() }
        do {
            let loaded = try identityProvider()
            identity = loaded
            ownCode = loaded.pairingCode
            ownFingerprint = loaded.fingerprint
            if let outgoingPeerFingerprint {
                peerFingerprint = loaded.registeredPeerFingerprints.first { $0 == outgoingPeerFingerprint }
            } else {
                peerFingerprint = loaded.peerFingerprint
            }
            identityError = nil
            #if os(macOS)
            if role == .mac, outgoingPeerFingerprint == nil {
                restoreDeviceListHistory(for: loaded)
            }
            #endif
            migrateSharedWithdrawalBindings()
        } catch {
            identityError = error.localizedDescription
        }
    }

    func pair() {
        guard phase == .idle, !cloudBusy, !cloudSharingBusy, personalPairing == nil,
              !personalDiscoveryBusy else { return }
        do {
            try savePairingCode(pairingInput)
            clearCloudPairingDraft()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func savePairingCode(_ code: String) throws {
        try savePairingCode(code, personalDiscovery: false)
    }

    func savePersonalPairingCode(_ code: String, exchangeID: UUID) throws {
        try savePairingCode(code, personalDiscovery: true, pairingRevision: exchangeID)
    }

    private func savePairingCode(_ code: String, personalDiscovery: Bool, pairingRevision: UUID? = nil) throws {
        guard let identity else { throw CloudFailure(L("この端末の鍵を読み込めませんでした。")) }
        if !personalDiscovery, let location = sharedCloudLocation, !location.isOwner,
           try PairingIdentity.fingerprint(forPairingCode: code) != location.ownerFingerprint {
            throw CloudFailure(L("この指紋は招待を送った端末と一致しません。相手の指紋を確認してください。"))
        }
        try identity.pair(with: code, pairingRevision: pairingRevision)
        refreshSharedWithdrawalSync()
        pauseCloudListener()
        peerFingerprint = identity.peerFingerprint
        pairingInput = ""
        error = nil
        armCloudListener()
    }

    var registeredPeerFingerprints: [String] { identity?.registeredPeerFingerprints ?? [] }

    func rememberedDisplayName(for fingerprint: String) -> String? {
        (cloudPreferences.object(forKey: cloudLocationKey + ".deviceName." + fingerprint) as? String)
            .flatMap(DeviceDisplayName.normalized)
    }

    private func receiveDisplayName(_ value: String) {
        guard phase == .connected, !isGuestTerminal,
              let fingerprint = peerPublicKeys?.fingerprint, registeredPeerFingerprints.contains(fingerprint),
              let name = DeviceDisplayName.normalized(value), peerDisplayName != name else { return }
        cloudPreferences.set(name, forKey: cloudLocationKey + ".deviceName." + fingerprint)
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

    func forgetPeer() {
        guard outgoingPeerFingerprint == nil, phase == .idle, !cloudBusy, !cloudSharingBusy, personalPairing == nil,
              !personalDiscoveryBusy, let fingerprint = identity?.peerFingerprint else { return }
        removeRegistration(fingerprint, announceToAccount: true)
    }

    private func hasActiveConnection(to fingerprint: String) -> Bool {
        guard !isGuestTerminal, phase != .resetting else { return false }
        if cloudBusy, let record = cloudRecord {
            return record.pair == "\(fingerprint)-\(ownFingerprint)" || record.pair == "\(ownFingerprint)-\(fingerprint)"
        }
        return (cloudBusy || (phase != .idle && phase != .ended)) && peerFingerprint == fingerprint
    }

    func disconnectRegisteredDevice(_ fingerprint: String) async {
        guard hasActiveConnection(to: fingerprint) else { return }
        await reset()
    }

    func unregisterDevice(_ fingerprint: String) async {
        await withdrawRegistration(fingerprint, announceToAccount: true)
    }

    func applyPersonalRevocation(_ revision: UUID, from fingerprint: String) async {
        guard identity?.recognizesPersonalRevocation(revision, from: fingerprint) == true else { return }
        await withdrawRegistration(fingerprint, announceToAccount: false)
    }

    var personalPairingRevocations: [String: UUID] { identity?.personalRevocations ?? [:] }

    private func withdrawRegistration(_ fingerprint: String, announceToAccount: Bool) async {
        guard outgoingPeerFingerprint == nil, registeredPeerFingerprints.contains(fingerprint) else { return }
        let active = hasActiveConnection(to: fingerprint)
        // Remove the key before yielding so a racing Offer cannot authenticate.
        removeRegistration(fingerprint, announceToAccount: announceToAccount)
        if active { await reset() }
    }

    private func removeRegistration(_ fingerprint: String, announceToAccount: Bool) {
        guard let identity else { return }
        if announceToAccount { queueSharedWithdrawal(of: fingerprint) }
        pauseCloudListener()
        invalidatePersonalPairing(with: fingerprint)
        identity.forgetPeer(fingerprint, announceToAccount: announceToAccount)
        try? pushRouteStore.remove(for: fingerprint)
        clearPushPairingQR()
        cloudPreferences.removeObject(forKey: cloudLocationKey + ".deviceName." + fingerprint)
        lastSeenCloudOffers = lastSeenCloudOffers.filter { $0.key.pair != "\(fingerprint)-\(ownFingerprint)" }
        var bindings = verifiedSharePeers
        for index in bindings.indices {
            bindings[index].fingerprints.remove(fingerprint)
        }
        verifiedSharePeers = bindings.filter { !$0.fingerprints.isEmpty }
        if cloudPairingFingerprint == fingerprint { clearCloudPairingDraft() }
        #if os(macOS)
        confirmedOwnTerminalDevices.remove(fingerprint)
        updateTerminalPeople { people in
            for index in people.indices { people[index].devices.removeAll { $0.id == fingerprint } }
            people.removeAll { $0.devices.isEmpty }
        }
        #endif
        if peerFingerprint == fingerprint || phase == .idle || phase == .ended {
            peerFingerprint = identity.peerFingerprint
        } else {
            objectWillChange.send()
        }
        if announceToAccount { republishPersonalRegistration() }
        armCloudListener()
    }

    var hasSharedCloudConnection: Bool { sharedCloudLocation != nil }

    enum OutgoingCloudRoute {
        case personal
        case shared(CloudSignalLocation)
    }

    private var knownOutgoingCloudLocations: [CloudSignalLocation] {
        get {
            guard let data = cloudPreferences.data(forKey: cloudLocationKey + ".knownShares"),
                  let locations = try? JSONDecoder().decode([CloudSignalLocation].self, from: data) else { return [] }
            return Array(locations.prefix(64))
        }
        set {
            let key = cloudLocationKey + ".knownShares"
            if newValue.isEmpty { cloudPreferences.removeObject(forKey: key) }
            else if let data = try? JSONEncoder().encode(Array(newValue.prefix(64))) { cloudPreferences.set(data, forKey: key) }
        }
    }

    func makeOutgoingSession(for fingerprint: String) -> SessionModel? {
        guard outgoingPeerFingerprint == nil, let identity,
              registeredPeerFingerprints.contains(fingerprint) else { return nil }
        let session = SessionModel(role: role, identityProvider: { identity.makeSessionIdentity() },
                                   cloudStore: injectedCloudStore, cloudPollInterval: cloudPollInterval,
                                   cloudPreferences: cloudPreferences, outgoingPeerFingerprint: fingerprint,
                                   pushRouteStore: pushRouteStore,
                                   sendAnswer: sendPushAnswer)
        session.usePushRegistration(from: self)
        session.pushProgress = pushProgress
        session.sendPushSignal = sendPushSignal
        #if os(macOS)
        session.deviceListOwner = self
        #endif
        return session
    }

    private var outgoingMacShares: [String: CloudSignalLocation] {
        get {
            guard let data = cloudPreferences.data(forKey: cloudLocationKey + ".outgoingMacShares") else { return [:] }
            return (try? JSONDecoder().decode([String: CloudSignalLocation].self, from: data)) ?? [:]
        }
        set {
            let key = cloudLocationKey + ".outgoingMacShares"
            if newValue.isEmpty { cloudPreferences.removeObject(forKey: key) }
            else if let data = try? JSONEncoder().encode(newValue) { cloudPreferences.set(data, forKey: key) }
        }
    }

    private var acceptedOutgoingShares: [CloudSignalLocation] {
        [sharedCloudLocation].compactMap { $0 } + knownOutgoingCloudLocations
    }

    var sharedMacRegistrationTargets: [String: CloudSignalLocation] {
        let locations = acceptedOutgoingShares
        var hosts = outgoingMacShares.filter { locations.contains($0.value) }
        for location in locations where !location.isOwner {
            switch location.ownerKind {
            case .mac: hosts[location.ownerFingerprint] = location
            case .phone: hosts.removeValue(forKey: location.ownerFingerprint)
            case nil: break
            }
        }
        return hosts
    }

    func rememberOutgoingMac(_ fingerprint: String, at location: CloudSignalLocation) {
        // Re-pairing needs a routing hint after the trust and server-side access grants are revoked.
        guard registeredPeerFingerprints.contains(fingerprint), acceptedOutgoingShares.contains(location),
              isSharedConnectionTarget(fingerprint, at: location) else { return }
        if outgoingMacShares[fingerprint] != location { outgoingMacShares[fingerprint] = location }
    }

    func selectSharedRegistration(_ fingerprint: String) -> Bool {
        guard canChangeCloudConnection, !registeredPeerFingerprints.contains(fingerprint),
              let location = sharedMacRegistrationTargets[fingerprint] else { return false }
        do {
            pauseCloudListener()
            defer { armCloudListener() }
            try useSharedCloudConnection(location)
            clearCloudPairingDraft()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func outgoingCloudRoute(for fingerprint: String) -> OutgoingCloudRoute? {
        guard registeredPeerFingerprints.contains(fingerprint) else { return nil }
        if let device = personalDevices.first(where: { $0.id == fingerprint }) {
            return device.kind == .mac ? .personal : nil
        }
        if let location = sharedCloudLocation, isSharedConnectionTarget(fingerprint, at: location) { return .shared(location) }
        guard let location = knownOutgoingCloudLocations.first(where: { isSharedConnectionTarget(fingerprint, at: $0) }) else { return nil }
        return .shared(location)
    }

    func connectOutgoingUsingCloud(via route: OutgoingCloudRoute) {
        guard outgoingPeerFingerprint != nil else { return }
        switch route {
        case .personal: connectUsingCloud(at: nil)
        case .shared(let location): connectUsingCloud(at: location)
        }
    }

    func canConnectUsingShare(to fingerprint: String) -> Bool {
        guard canChangeCloudConnection, let location = sharedCloudLocation else { return false }
        return isSharedConnectionTarget(fingerprint, at: location)
    }

    private func isSharedConnectionTarget(_ fingerprint: String, at location: CloudSignalLocation) -> Bool {
        guard registeredPeerFingerprints.contains(fingerprint) else { return false }
        if personalDevices.contains(where: { $0.id == fingerprint && $0.kind == .phone }) { return false }
        if !location.isOwner { return location.ownerKind != .phone && location.ownerFingerprint == fingerprint }
        guard location.ownerFingerprint == ownFingerprint else { return false }
        return verifiedSharePeers.contains { $0.location == location && $0.fingerprints.contains(fingerprint) }
    }

    private struct SharePeerBinding: Codable {
        let location: CloudSignalLocation
        var fingerprints: Set<String>
    }

    private var verifiedSharePeers: [SharePeerBinding] {
        get {
            guard let data = cloudPreferences.data(forKey: cloudSharePeersKey) else { return [] }
            return (try? JSONDecoder().decode([SharePeerBinding].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty {
                cloudPreferences.removeObject(forKey: cloudSharePeersKey)
            } else if let data = try? JSONEncoder().encode(newValue) {
                cloudPreferences.set(data, forKey: cloudSharePeersKey)
            }
        }
    }

    private func rememberSharedPeer(_ fingerprint: String, at location: CloudSignalLocation) {
        guard acceptedOutgoingShares.contains(location),
              location.ownerFingerprint == (location.isOwner ? ownFingerprint : fingerprint),
              registeredPeerFingerprints.contains(fingerprint) else { return }
        var bindings = verifiedSharePeers
        if bindings.contains(where: { $0.location == location && $0.fingerprints.contains(fingerprint) }) { return }
        var binding = bindings.firstIndex { $0.location == location }.map { bindings.remove(at: $0) }
            ?? SharePeerBinding(location: location, fingerprints: [])
        binding.fingerprints.insert(fingerprint)
        bindings.append(binding)
        verifiedSharePeers = bindings
        refreshSharedWithdrawalSync()
    }

    private func migrateSharedWithdrawalBindings() {
        let key = cloudLocationKey + ".memberBindingsMigrated"
        guard outgoingPeerFingerprint == nil, identity != nil, !cloudPreferences.bool(forKey: key) else { return }
        // Older releases remembered the participant's accepted zone and pinned owner separately.
        for location in Set(acceptedOutgoingShares) where !location.isOwner {
            rememberSharedPeer(location.ownerFingerprint, at: location)
        }
        cloudPreferences.set(true, forKey: key)
    }

    private var canChangeCloudConnection: Bool {
        phase == .idle && !registrationBusy && !pushBusy && !cloudBusy && !cloudSharingBusy &&
            personalPairing == nil && !personalDiscoveryBusy
    }

    private func cloudStore(for location: CloudSignalLocation?) -> any CloudSignalStore {
        injectedCloudStore ?? PrivateCloudSignalStore(location: location)
    }

    #if os(macOS)
    func existingCloudInvitation() async throws -> CKShare? {
        try await performCloudSharing {
            guard let (location, share) = try await CloudConnectionSharing.existing(ownerFingerprint: self.ownFingerprint) else {
                self.cloudInvitation = nil
                return nil
            }
            try self.useSharedCloudConnection(location)
            self.cloudInvitation = share
            return share
        }
    }
    #endif

    @discardableResult
    func prepareCloudInvitation() async -> CKShare? {
        var preparedShare: CKShare?
        await updateCloudSharing {
            self.cloudInvitation = nil
            let (location, share) = try await CloudConnectionSharing.prepare(ownerFingerprint: self.ownFingerprint)
            try self.useSharedCloudConnection(location)
            self.cloudInvitation = share
            preparedShare = share
        }
        return preparedShare
    }

    func acceptCloudInvitation(_ metadata: CKShare.Metadata) async {
        await updateCloudSharing {
            let location = try await CloudConnectionSharing.accept(metadata)
            try self.useSharedCloudConnection(location)
        }
    }

    func findSharedCloudConnection() async {
        await updateCloudSharing {
            let locations = try await CloudConnectionSharing.availableConnections()
            let selected = locations.filter { $0.ownerFingerprint == self.peerFingerprint }
            let matching = selected.isEmpty ? locations : selected
            guard matching.count == 1, let location = matching.first else {
                throw CloudFailure(matching.isEmpty
                    ? L("この Apple Account で使える共有が見つかりません。相手からの招待を開いてください。")
                    : L("複数の共有があります。接続する端末からの招待を開いてください。"))
            }
            try self.useSharedCloudConnection(location)
        }
    }

    private func useSharedCloudConnection(_ location: CloudSignalLocation) throws {
        if !location.isOwner, registeredPeerFingerprints.contains(location.ownerFingerprint) {
            try identity?.selectPeer(fingerprint: location.ownerFingerprint)
            peerFingerprint = identity?.peerFingerprint
        }
        let data = try JSONEncoder().encode(location)
        let previous = [sharedCloudLocation].compactMap { $0 }.filter { $0.ownerFingerprint != location.ownerFingerprint }
        let active = [location] + previous
        knownOutgoingCloudLocations = active + knownOutgoingCloudLocations.filter { stored in
            !active.contains { $0.ownerFingerprint == stored.ownerFingerprint }
        }
        if sharedCloudLocation != location {
            cloudInvitation = nil
            clearCloudPairingDraft()
            lastSeenCloudOffers.removeAll()
        }
        cloudPreferences.set(data, forKey: cloudLocationKey)
        sharedCloudLocation = location
        refreshSharedWithdrawalSync()
        cloudSharingStatus = location.isOwner || registeredPeerFingerprints.contains(location.ownerFingerprint)
            ? L("共有の準備ができました。") : L("相手と端末の指紋を照合してください。")
    }

    func usePersonalCloudConnection() {
        guard canChangeCloudConnection else { return }
        pauseCloudListener()
        if let sharedCloudLocation { knownOutgoingCloudLocations.removeAll { $0 == sharedCloudLocation } }
        cloudPreferences.removeObject(forKey: cloudLocationKey)
        sharedCloudLocation = nil
        refreshSharedWithdrawalSync()
        cloudInvitation = nil
        cloudSharingStatus = nil
        lastSeenCloudOffers.removeAll()
        clearCloudPairingDraft()
        armCloudListener()
    }

    func exchangeCloudPairingKeys(expectedPeer: String? = nil) async {
        guard let location = sharedCloudLocation, !ownCode.isEmpty else { return }
        await updateCloudSharing {
            self.clearCloudPairingDraft()
            guard let pending = try await CloudPairingExchange.exchange(
                ownCode: self.ownCode, location: location, retired: self.identity?.retiredPairings ?? [:]
            ) else {
                self.cloudSharingStatus = L("相手が鍵を送ったら、もう一度「公開鍵を交換」を押してください。")
                return
            }
            let fingerprint = try PairingIdentity.fingerprint(forPairingCode: pending.code)
            guard self.sharedCloudLocation == location else { throw CloudSignalStoreError.sharedAccountChanged }
            if (!location.isOwner && fingerprint != location.ownerFingerprint) ||
                (expectedPeer != nil && fingerprint != expectedPeer) {
                throw CloudFailure(L("受け取った鍵が登録先の端末の指紋と一致しません。相手に公開鍵を確認してください。"))
            }
            self.cloudPairingDraft = pending
            self.cloudPairingFingerprint = fingerprint
        }
    }

    func confirmCloudPairing() async {
        guard let location = sharedCloudLocation, let pending = cloudPairingDraft else { return }
        await updateCloudSharing {
            try await CloudPairingExchange.validateCurrent(pending, ownCode: self.ownCode)
            try Task.checkCancellation()
            guard self.sharedCloudLocation == location else { throw CloudSignalStoreError.sharedAccountChanged }
            guard pending.expiresAt > Date() else {
                self.clearCloudPairingDraft()
                throw CloudFailure(L("公開鍵の交換期限が切れました。もう一度交換してください。"))
            }
            try self.savePairingCode(pending.code, personalDiscovery: false, pairingRevision: pending.registrationRevision)
            if let fingerprint = self.identity?.peerFingerprint {
                self.rememberSharedPeer(fingerprint, at: location)
            }
            self.clearCloudPairingDraft()
            self.pendingCloudKeyCleanups.append(pending)
            do {
                try await self.cleanUpCloudKey(pending)
                self.cloudSharingStatus = L("照合した公開鍵をこの端末に保存しました。")
            } catch {
                self.cloudSharingStatus = L("端末の登録は完了しました。次に iCloud に接続するときに、共有した鍵の消去を再試行します。")
            }
        }
    }

    private var pendingCloudKeyCleanups: [CloudPairingExchange.PendingKey] {
        get {
            guard let data = cloudPreferences.data(forKey: cloudCleanupKey) else { return [] }
            return (try? JSONDecoder().decode([CloudPairingExchange.PendingKey].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty {
                cloudPreferences.removeObject(forKey: cloudCleanupKey)
            } else if let data = try? JSONEncoder().encode(newValue) {
                cloudPreferences.set(data, forKey: cloudCleanupKey)
            }
        }
    }

    private func cleanUpCloudKey(_ pending: CloudPairingExchange.PendingKey) async throws {
        try await CloudPairingExchange.consume(pending)
        pendingCloudKeyCleanups.removeAll { $0 == pending }
    }

    private func retryCloudKeyCleanup() {
        guard outgoingPeerFingerprint == nil, injectedCloudStore == nil else { return }
        let pending = pendingCloudKeyCleanups
        guard cloudKeyCleanup == nil, !pending.isEmpty else { return }
        cloudKeyCleanup = Task { [weak self] in
            for key in pending {
                guard !Task.isCancelled else { break }
                try? await self?.cleanUpCloudKey(key)
            }
            self?.cloudKeyCleanup = nil
        }
    }

    private func clearCloudPairingDraft() {
        cloudPairingDraft = nil
        cloudPairingFingerprint = nil
    }

    private func updateCloudSharing(_ operation: () async throws -> Void) async {
        do { try await performCloudSharing(operation) }
        catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }

    private func performCloudSharing<T>(_ operation: () async throws -> T) async throws -> T {
        guard canChangeCloudConnection else {
            throw CloudFailure(L("共有を設定するには、接続や端末登録を終了してください。"))
        }
        cloudSharingBusy = true
        pauseCloudListener()
        cloudSharingStatus = nil
        error = nil
        defer {
            cloudSharingBusy = false
            armCloudListener()
        }
        return try await operation()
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

    private func prepareOffer() async {
        guard phase == .idle, let identity, let peerFingerprint else { return }
        let attempt = generation
        do {
            let stun = try configuredSTUN()
            setConnectionDirection(outgoing: true)
            phase = .preparingOffer
            advanceConnectionProgress(to: .gathering)
            error = nil
            let sdp = try await transport.createOffer(stunURL: stun)
            guard attempt == generation, phase == .preparingOffer else { return }
            let offer = try identity.makeOffer(sdp: sdp, to: peerFingerprint)
            offerID = offer.id
            outbound = offer.token
            manualOfferDeadline = cloudBusy ? nil : offer.deadline
            phase = .awaitingAnswer
            if let manualOfferDeadline, role == .phone || usesPushSignaling {
                scheduleManualOfferExpiry(at: manualOfferDeadline)
            }
        } catch {
            if attempt == generation, !Task.isCancelled { await actionFailed(error, beganConnection: phase != .idle) }
        }
    }

    func createAnswer() async {
        guard canChangeCloudConnection else { return }
        pauseCloudListener()
        defer { armCloudListener() }
        await prepareAnswer(from: inbound, matching: nil)
    }

    @discardableResult
    private func prepareAnswer(from token: String, matching expectedID: UUID?, from fingerprint: String? = nil,
                               sharedLocation: CloudSignalLocation? = nil) async -> PairingIdentity.ProtocolRejection? {
        guard role == .mac, phase == .idle, let identity, !identity.registeredPeerFingerprints.isEmpty else { return nil }
        let attempt = generation
        do {
            let stun = try configuredSTUN()
            let offer = try identity.readOffer(token.trimmingCharacters(in: .whitespacesAndNewlines), matching: expectedID, from: fingerprint)
            if let sharedLocation, let fingerprint {
                rememberSharedPeer(fingerprint, at: sharedLocation)
            }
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

    private func answerVerifiedOffer(sdp: String, id: UUID, identity: PairingIdentity, stun: String?) async throws {
        let attempt = generation
        incomingProtocolIssue = nil
        peerFingerprint = identity.peerFingerprint
        signalingKeys = identity.verifiedSignalingKeys
        #if os(macOS)
        authenticatedIncomingTerminalPeer = identity.peerFingerprint
        #endif
        setConnectionDirection(outgoing: false)
        phase = .preparingAnswer
        error = nil
        let answer = try await transport.createAnswer(sdp: sdp, stunURL: stun)
        guard attempt == generation, phase == .preparingAnswer else { return }
        outbound = try identity.makeAnswer(sdp: answer, for: id)
        inbound = ""
        phase = .connecting
    }

    func acceptAnswer() async {
        guard !cloudBusy, !pushBusy else { return }
        await applyAnswer(inbound)
    }

    func acceptsPushAnswer(session: UUID) -> Bool {
        awaitingBilateralAnswer && phase == .awaitingAnswer && session == offerID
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
            if outgoingPeerFingerprint == nil { peerFingerprint = identity.peerFingerprint }
            signalingKeys = identity.verifiedSignalingKeys
            clearManualOfferExpiry()
            advanceConnectionProgress(to: .receivedAnswer)
            phase = .connecting
            error = nil
            try await transport.acceptAnswer(sdp: sdp)
            if attempt == generation {
                advanceConnectionProgress(to: .connecting)
                inbound = ""
            }
            return true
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
                await actionFailed(error, beganConnection: phase != .awaitingAnswer)
            }
            return false
        }
    }

    private func actionFailed(_ cause: Error, beganConnection: Bool) async {
        error = cause.localizedDescription
        if beganConnection {
            clearManualOfferExpiry()
            clearTerminal()
            phase = .ended
            await transport.close()
        }
    }

    private func setConnectionDirection(outgoing: Bool) {
        isConnectingToPeer = outgoing
        #if os(macOS)
        updateRemoteTerminalAuthorization()
        #endif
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
                self.error = L("Mac が応答しませんでした。接続先で JIKA が起動していることを確認して、もう一度接続してください。")
                self.pushStatus = self.error
            } else {
                self.error = L("Offer の期限が切れました。新しい Offer を作成してください。")
            }
            self.phase = .ended
        }
    }

    private func clearManualOfferExpiry() {
        manualOfferExpiry?.cancel()
        manualOfferExpiry = nil
        manualOfferDeadline = nil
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
        automaticCloudListeningEnabled && identityError == nil && !pushBusy && !registrationBusy && !cloudBusy && !cloudSharingBusy &&
            personalPairing == nil && !personalDiscoveryBusy && (phase == .idle || phase == .ended)
    }

    private func updateCloudListener() {
        if canListenForCloudOffers { armCloudListener() }
        else { pauseCloudListener() }
    }

    private func pauseCloudListener() {
        guard !cloudListeners.isEmpty else { return }
        for listener in cloudListeners { listener.cancel() }
        cloudListeners.removeAll()
        listeningPeers.removeAll()
        listenerIssues.removeAll()
        cloudListening = false
        if !cloudBusy { cloudStatus = nil }
    }

    private func armCloudListener() {
        guard canListenForCloudOffers, !ownFingerprint.isEmpty else { return }
        let registered = Set(registeredPeerFingerprints)
        var routes: [CloudSignalLocation?: Set<String>] = [:]
        let shares = Set(acceptedOutgoingShares)
        let personal = shares.isEmpty ? registered : registered.intersection(personalDevices.map(\.id))
        if !personal.isEmpty { routes[nil] = personal }
        for location in shares {
            let peers: Set<String>
            if location.isOwner {
                guard location.ownerFingerprint == ownFingerprint else { continue }
                // On the selected owner share, a correctly signed first Offer can establish a route binding.
                // Other remembered shares only listen for members already bound to that specific share.
                peers = location == sharedCloudLocation ? registered :
                    registered.intersection(verifiedSharePeers.first { $0.location == location }?.fingerprints ?? [])
            } else {
                peers = registered.intersection([location.ownerFingerprint])
            }
            if !peers.isEmpty { routes[location] = peers }
        }
        guard routes != listeningPeers else { return }
        pauseCloudListener()
        guard !routes.isEmpty else { return }
        listeningPeers = routes
        retryCloudKeyCleanup()
        cloudStatus = Self.waitingForCloudOfferStatus
        cloudListening = true
        cloudListeners = routes.map { watchCloudRoute($0.key, peers: $0.value) }
    }

    private func watchCloudRoute(_ location: CloudSignalLocation?, peers: Set<String>) -> Task<Void, Never> {
        let initialStore = incomingStoreFactory?(location) ?? cloudStore(for: location)
        let mailboxes = peers.sorted().map { (peer: $0, pair: "\($0)-\(ownFingerprint)") }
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
                                signal, pair: mailbox.pair, from: mailbox.peer, store: store, location: location
                            ) == true { return }
                        } catch {
                            guard !Task.isCancelled else { return }
                            mailboxError = error
                        }
                    }
                    if let mailboxError { throw mailboxError }
                    self?.updateListenerIssue(nil, at: location)
                    try await Task.sleep(for: pollInterval ?? .seconds(idleDelay))
                    idleDelay = min(30, idleDelay * 1.5)
                } catch {
                    guard !Task.isCancelled else { return }
                    let retry = CloudSignalStoreError.retryDelay(for: error)
                    self?.updateListenerIssue(retry == nil ? error.localizedDescription : L("iCloud に再接続しています"), at: location)
                    let delay = max(retry ?? 30, idleDelay)
                    do { try await Task.sleep(for: pollInterval ?? .seconds(delay)) }
                    catch { return }
                    if let storeError = error as? CloudSignalStoreError, case .accountChanged = storeError,
                       let refreshed = self?.incomingStoreFactory?(location) ?? self?.cloudStore(for: location) {
                        store = refreshed
                    }
                    needsAccountCheck = true
                    idleDelay = min(60, idleDelay * 2)
                }
            }
        }
    }

    private func updateListenerIssue(_ issue: String?, at location: CloudSignalLocation?) {
        guard listeningPeers[location] != nil else { return }
        listenerIssues[location] = issue
        let status = listenerIssues.values.first.map { reason in
            listenerIssues.count < listeningPeers.count ? L("一部の接続先を待ち受けできません。\(reason)") : reason
        } ?? Self.waitingForCloudOfferStatus
        if cloudStatus != status { cloudStatus = status }
    }

    private func handleCloudOffer(_ signal: CloudSignal, pair: String, from fingerprint: String, store: any CloudSignalStore,
                                  location: CloudSignalLocation?) -> Bool {
        let mailbox = IncomingMailbox(location: location, pair: pair)
        guard canListenForCloudOffers, listeningPeers[location]?.contains(fingerprint) == true,
              signal.id != lastSeenCloudOffers[mailbox], signal.answer == nil else { return false }
        lastSeenCloudOffers[mailbox] = signal.id
        guard signal.expiresAt > Date() else {
            removeCloudRecord(pair: pair, id: signal.id, store: store)
            return false
        }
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
            try await self.answerCloudOffer(signal, pair: pair, from: fingerprint, store: store, location: location)
        }
        return true
    }

    func connectUsingCloud() {
        connectUsingCloud(at: sharedCloudLocation)
    }

    private func connectUsingCloud(at location: CloudSignalLocation?) {
        guard canChangeCloudConnection, let peerFingerprint, !ownFingerprint.isEmpty else { return }
        if let location, !isSharedConnectionTarget(peerFingerprint, at: location) {
            error = location.isOwner
                ? L("iCloud の共有で、この端末と公開鍵を交換して指紋を照合してください。")
                : L("iCloud の共有で接続するには、招待を送った端末を選んでください。")
            return
        }
        usesPushSignaling = false
        let store = cloudStore(for: location)
        let pair = "\(ownFingerprint)-\(peerFingerprint)"
        pauseCloudListener()
        retryCloudKeyCleanup()
        connectionProgress = ConnectionProgress(method: .cloud, usesSTUN: useSTUN)
        beginCloudExchange(expiresAt: Date().addingTimeInterval(300), outgoing: true) {
            try await self.sendCloudOffer(pair: pair, store: store)
        }
    }

    private struct CloudFailure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    private func beginCloudExchange(expiresAt: Date, outgoing: Bool, operation: @escaping @MainActor () async throws -> Void) {
        setConnectionDirection(outgoing: outgoing)
        cloudBusy = true
        error = nil
        cloudStatus = outgoing ? L("iCloud アカウントを確認中") : L("接続の応答を準備しています")
        cloudDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, min(300, expiresAt.timeIntervalSinceNow)))) }
            catch { return }
            await self?.failCloudExchange(L("iCloud での接続交換が期限切れになりました。接続先の Mac で JIKA が起動していることを確認し、もう一度接続してください。"))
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
        cloudStatus = L("接続を準備しています")
        await prepareOffer()
        try Task.checkCancellation()
        guard phase == .awaitingAnswer, let id = offerID else {
            throw CloudFailure(error ?? L("Offer を作成できませんでした。"))
        }
        let signal = CloudSignal(id: id, offer: outbound, expiresAt: Date().addingTimeInterval(300), answer: nil)
        cloudRecord = (store, pair, id)
        cloudStatus = L("接続要求を送っています")
        advanceConnectionProgress(to: .sendingOffer)
        // If a reset races with the server save, clear once more after its completion.
        do {
            defer { if Task.isCancelled { removeCloudRecord(pair: pair, id: id, store: store) } }
            try await store.putOffer(signal, pair: pair)
        }
        try Task.checkCancellation()
        cloudStatus = L("Mac の応答を待っています")
        advanceConnectionProgress(to: .waitingForAnswer)
        GuestDiagnostics.record("icloud.offer.sent session=\(id)")
        while phase == .awaitingAnswer {
            let reply = try await store.fetch(pair: pair)
            try Task.checkCancellation()
            guard let reply, reply.id == id else {
                throw CloudFailure(L("iCloud の Offer が取り消されたか更新されました。新しい接続を開始してください。"))
            }
            if let token = reply.answer {
                GuestDiagnostics.record("icloud.answer.received session=\(id)")
                cloudStatus = L("Mac と接続中")
                await applyAnswer(token)
                try Task.checkCancellation()
                guard phase == .connecting || phase == .connected else {
                    throw CloudFailure(error ?? L("Mac の Answer を検証できませんでした。"))
                }
                return
            }
            try await Task.sleep(for: cloudPollInterval ?? .seconds(1.5))
        }
    }

    private func answerCloudOffer(_ signal: CloudSignal, pair: String, from fingerprint: String, store: any CloudSignalStore,
                                  location: CloudSignalLocation?) async throws {
        GuestDiagnostics.record("icloud.offer.received session=\(signal.id)")
        if let rejection = await prepareAnswer(from: signal.offer, matching: signal.id, from: fingerprint, sharedLocation: location) {
            try Task.checkCancellation()
            try await store.putAnswer(rejection.token, for: signal.id, pair: pair)
            try Task.checkCancellation()
            // The initiating device clears this record after it has read our reply.
            finishCloudExchange(clearRecord: false)
            armCloudListener()
            return
        }
        try Task.checkCancellation()
        guard phase == .connecting, !outbound.isEmpty else {
            throw CloudFailure(error ?? L("相手の Offer を処理できませんでした。"))
        }
        #if os(macOS)
        let sameAccount = location == nil ? (try? await store.confirmsSameAppleAccount()) : false
        try Task.checkCancellation()
        if incomingCloudAccount == .checking {
            // A confirmed shared route does not depend on remaining in the same account.
            incomingCloudAccount = sameAccount == false ? .unrelated : .bound
            if sameAccount == true, let authenticatedIncomingTerminalPeer {
                markTerminalDeviceAsSameAccount(authenticatedIncomingTerminalPeer)
            }
        }
        #endif
        cloudStatus = L("接続の応答を送っています")
        try await store.putAnswer(outbound, for: signal.id, pair: pair)
        GuestDiagnostics.record("icloud.answer.sent session=\(signal.id)")
        try Task.checkCancellation()
        cloudStatus = L("接続を確立しています")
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
            if connectedAt == nil { connectedAt = .now }
            if newlyConnected {
                pendingTerminalReturn?.didConnect()
                pendingScreenReturn?.didConnect()
            }
            phase = .connected
            advanceConnectionProgress(to: .connected)
            if newlyConnected, signalingKeys != nil { transport.startDisplayNameExchange() }
            #if os(macOS)
            if newlyConnected, cloudBusy, let fingerprint = peerPublicKeys?.fingerprint {
                (deviceListOwner ?? self).addToDeviceList([fingerprint])
            }
            updateRemoteTerminalAuthorization()
            // WebKit also emits this event when ICE switches candidate pairs mid-session.
            if newlyConnected, let peer = registeredScreenPeer { applyReceiverScreenPolicy(for: peer, initial: true) }
            #endif
            error = nil
            if cloudBusy { finishCloudExchange(clearRecord: isConnectingToPeer) }
        case .disconnected:
            GuestDiagnostics.record("connection.transport.disconnected")
            if usesPushSignaling && phase == .awaitingAnswer {
                pushProgress.record(.failed(.connectionEnded), for: activePushProgressID)
                pushStatus = L("接続が終了しました")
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
            GuestDiagnostics.record("connection.transport.failed")
            let interrupted = phase == .connected && transport.connectionWasInterrupted
            if usesPushSignaling && phase == .awaitingAnswer {
                pushProgress.record(.failed(.connectionEnded), for: activePushProgressID)
                pushStatus = L("接続が終了しました")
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
                if isConnectingToPeer { enqueue(.requestPermission) }
                #if os(macOS)
                updateRemoteTerminalAuthorization()
                if !isConnectingToPeer { publishTerminalPermission() }
                #endif
            }
        case .terminalClosed:
            if terminalChannelReady {
                clearTerminal()
                if isConnectingToPeer { terminalState = .closed(L("ターミナル用の通信が閉じました。")) }
            }
            if phase == .connected && isConnectingToPeer { onTerminalChannelClosed?() }
        case .terminal(let frame):
            if phase == .connected && terminalChannelReady { receiveTerminal(frame) }
        }
    }

    func reset() async {
        guard phase != .resetting else { return }
        if registrationInvite != nil || registrationBusy { cancelKeyRegistration() }
        if usesPushSignaling && phase == .awaitingAnswer {
            GuestDiagnostics.record("push.answer.wait-cancelled")
        }
        usesPushSignaling = false
        pushStatus = nil
        clearRegisteredScreenPermissions()
        generation = UUID()
        clearManualOfferExpiry()
        pauseCloudListener()
        finishCloudExchange()
        clearTerminal()
        phase = .resetting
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
        var errorDescription: String? { L("外部アドレスを調べるための接続先が無効です。") }
    }

    var canOpenRemoteTerminal: Bool { phase == .connected && isConnectingToPeer }

    func recoverTerminalChannel(tab: UUID, source: Date) async {
        guard canOpenRemoteTerminal, !isGuestTerminal, connectedAt == source, !terminalChannelReady else { return }
        preferredTerminalTabOnReconnect = tab
        pendingTerminalReturn = PeerToolReturnPermission(source: source)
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
        var errorDescription: String? { L("接続先のMacで画面共有を開始できません。") }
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

    func receiverServices(for fingerprint: String) -> ReceiverServices {
        guard let device = terminalPerson(for: fingerprint)?.devices.first(where: { $0.id == fingerprint }) else {
            return ReceiverServices()
        }
        let inherited = terminalAccessAllowed(for: fingerprint)
        return ReceiverServices(terminalEnabled: device.terminalEnabled ?? inherited,
                                terminalInputAllowed: device.terminalInputAllowed ?? inherited,
                                screenEnabled: device.screenDisplayUUID != nil,
                                screenDisplayID: device.screenDisplayUUID.flatMap(resolveReceiverScreenDisplay),
                                screenControlAllowed: device.screenControlAllowed == true)
    }

    func setReceiverTerminalEnabled(_ enabled: Bool, for fingerprint: String) {
        updateReceiverDevice(fingerprint) { $0.terminalEnabled = enabled }
    }

    func setReceiverTerminalInputAllowed(_ allowed: Bool, for fingerprint: String) {
        updateReceiverDevice(fingerprint) { $0.terminalInputAllowed = allowed }
    }

    func setReceiverScreenDisplay(_ display: CGDirectDisplayID?, for fingerprint: String) {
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
        updateReceiverDevice(fingerprint) { device in
            device.screenControlAllowed = allowed && device.screenDisplayUUID.flatMap(resolveReceiverScreenDisplay) != nil
        }
        applyReceiverScreenPolicy(for: fingerprint)
    }

    private func updateReceiverDevice(_ fingerprint: String, change: (inout TerminalPerson.Device) -> Void) {
        guard registeredPeerFingerprints.contains(fingerprint) else { return }
        updateTerminalPeople { people in
            guard let person = people.firstIndex(where: { $0.devices.contains { $0.id == fingerprint } }),
                  let device = people[person].devices.firstIndex(where: { $0.id == fingerprint }) else { return }
            change(&people[person].devices[device])
        }
    }

    private func applyReceiverScreenPolicy(for fingerprint: String, initial: Bool = false) {
        guard registeredScreenPeer == fingerprint else { return }
        let services = receiverServices(for: fingerprint)
        let publishDenial = !services.screenEnabled && (initial || displayObserver != nil)
        if !services.screenEnabled {
            displayObserver = nil
        } else if displayObserver == nil {
            let wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)
            displayObserver = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .merge(with: wake).receive(on: DispatchQueue.main)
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
        if let peer = registeredScreenPeer {
            setReceiverScreenDisplay(nil, for: peer)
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

    func createRemoteTerminalTab() {
        guard canCreateRemoteTerminalTab else { return }
        let requestID = UUID()
        tabCreationRequest = requestID
        selectCreatedTabOnReply = true
        remoteTabCreationError = nil
        enqueue(.createTab(requestID: requestID))
        tabCreationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.tabCreationRequest == requestID else { return }
            self.finishTabCreation(error: L("Mac から新しいタブの応答がありません。タブ一覧を確認してください。"))
        }
    }

    private func finishTabCreation(error: String? = nil) {
        tabCreationTimeout?.cancel()
        tabCreationTimeout = nil
        if let id = tabCreationRequest, let index = outbox.firstIndex(of: .createTab(requestID: id)) {
            queuedBytes -= frameCost(outbox.remove(at: index))
        }
        tabCreationRequest = nil
        selectCreatedTabOnReply = false
        remoteTabCreationError = error
    }

    func openTerminal(columns: Int, rows: Int) {
        guard canOpenRemoteTerminal, terminalChannelReady, terminalID == nil,
              !isGuestTerminal || guestTerminalAllowed,
              (1...500).contains(columns), (1...300).contains(rows) else { return }
        remoteTerminalRequested = true
        remoteTerminalGrid = (columns, rows)
        if remoteTerminalTabsAvailable && !remoteTerminalTabs.isEmpty {
            openPreferredRemoteTerminalTab()
            return
        }
        remoteTerminalTabsAvailable = false
        terminalState = .opening
        enqueue(.requestTabs)
        openTimeout?.cancel()
        openTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.remoteTerminalRequested,
                  !self.remoteTerminalTabsAvailable else { return }
            self.terminalState = .closed(L("接続先の Mac からタブ一覧を取得できませんでした。"))
        }
    }

    func selectRemoteTerminalTab(_ id: UUID, userInitiated: Bool = true) {
        guard canOpenRemoteTerminal, terminalChannelReady,
              remoteTerminalTabs.contains(where: { $0.id == id }) else { return }
        if userInitiated { selectCreatedTabOnReply = false }
        guard selectedRemoteTerminalTabID != id || terminalID == nil else { return }
        remoteTerminalRequested = true
        closeRemoteTerminalAttachment()
        selectedRemoteTerminalTabID = id
        attachRemoteTerminal(tabID: id)
    }

    func selectAdjacentRemoteTerminalTab(forward: Bool) {
        guard let selectedRemoteTerminalTabID,
              let index = remoteTerminalTabs.firstIndex(where: { $0.id == selectedRemoteTerminalTabID }) else { return }
        let adjacent = index + (forward ? 1 : -1)
        guard remoteTerminalTabs.indices.contains(adjacent) else { return }
        selectRemoteTerminalTab(remoteTerminalTabs[adjacent].id)
    }

    private func attachRemoteTerminal(tabID: UUID) {
        let id = UUID()
        let (columns, rows) = remoteTerminalGrid
        openTimeout?.cancel()
        terminalDisplay.reset()
        terminalDisplay.setGrid(columns: columns, rows: rows)
        terminalID = id
        terminalState = .opening
        enqueue(.openTab(id: id, tabID: tabID, columns: columns, rows: rows))
        openTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.terminalID == id, self.terminalState == .opening else { return }
            self.closeTerminal()
            self.terminalState = .closed(L("Mac から応答がありません。Mac のターミナル共有を確認してください。"))
        }
    }

    func sendTerminalInput(_ data: Data) {
        guard terminalState == .active, remoteTerminalInputAllowed, let id = terminalID else { return }
        enqueueBytes(data, id: id, outgoingFromHost: false)
    }

    func resizeTerminal(columns: Int, rows: Int) {
        // The initial grid was sent in open. The surface reports its current
        // viewport once the Mac confirms the attachment.
        guard terminalState == .active, remoteTerminalInputAllowed, let id = terminalID else { return }
        let frame = TerminalFrame.resize(id: id, columns: columns, rows: rows)
        if frame.isValid {
            remoteTerminalGrid = (columns, rows)
            enqueue(frame)
        }
    }

    func closeTerminal() {
        guard remoteTerminalRequested else { return }
        finishTabCreation()
        tabsAwaitingClosure.removeAll()
        remoteTabClosureError = nil
        remoteTerminalRequested = false
        closeRemoteTerminalAttachment()
        terminalState = .closed(L("リモート操作を終了しました。"))
    }

    private func closeRemoteTerminalAttachment() {
        openTimeout?.cancel()
        openTimeout = nil
        remoteTerminalAppearance = nil
        if let id = terminalID {
            terminalID = nil
            enqueue(.close(id: id))
        }
    }

    private func openPreferredRemoteTerminalTab(fallbackIndex: Int = 0) {
        let restored = remoteTerminalTabs.first { $0.id == preferredTerminalTabOnReconnect }
        preferredTerminalTabOnReconnect = nil
        if !remoteTerminalTabs.isEmpty {
            let id = selectedRemoteTerminalTabID ?? restored?.id ?? remoteTerminalTabs[min(fallbackIndex, remoteTerminalTabs.count - 1)].id
            selectRemoteTerminalTab(id, userInitiated: false)
        } else {
            terminalState = .closed(remoteTerminalAllowed ? L("このMacで開いているターミナルはありません。") :
                                    L("共有できるターミナルがありません。Mac の操作許可を確認して、もう一度開いてください。"))
        }
    }

    private func receiveRemoteTerminalTabs(_ tabs: [TerminalTabInfo], more: Bool, allowsCreation: Bool) {
        guard pendingRemoteTerminalTabs.count + tabs.count <= Self.maxCatalogTabs else {
            failTerminal(L("接続先のタブ一覧が大きすぎます。"))
            return
        }
        for tab in tabs {
            guard pendingRemoteTerminalTabIDs.insert(tab.id).inserted else {
                failTerminal(L("接続先から無効なタブ一覧を受信しました。"))
                return
            }
        }
        pendingRemoteTerminalTabs.append(contentsOf: tabs)
        guard !more else { return }
        let catalog = pendingRemoteTerminalTabs
        guard Set(catalog.map(\.number)).count == catalog.count else {
            failTerminal(L("接続先から無効なタブ一覧を受信しました。"))
            return
        }
        let ids = pendingRemoteTerminalTabIDs
        pendingRemoteTerminalTabs.removeAll(keepingCapacity: true)
        pendingRemoteTerminalTabIDs.removeAll(keepingCapacity: true)
        let isInitialCatalog = !remoteTerminalTabsAvailable
        let previousIndex = remoteTerminalTabs.firstIndex { $0.id == selectedRemoteTerminalTabID }
        remoteTerminalTabs = catalog
        if !tabsAwaitingClosure.isEmpty { tabsAwaitingClosure.formIntersection(ids) }
        remoteAllowsTabCreation = allowsCreation
        remoteTerminalTabsAvailable = true
        if let id = selectedRemoteTerminalTabID, !ids.contains(id) {
            closeRemoteTerminalAttachment()
            terminalDisplay.reset()
            selectedRemoteTerminalTabID = nil
        }
        if remoteTerminalRequested && (isInitialCatalog || selectedRemoteTerminalTabID == nil) {
            GuestDiagnostics.record("viewer.terminal.catalog")
            openTimeout?.cancel()
            openTimeout = nil
            openPreferredRemoteTerminalTab(fallbackIndex: previousIndex ?? 0)
        }
    }

    private func receiveTerminal(_ frame: TerminalFrame) {
        switch (isConnectingToPeer, frame) {
        case let (true, .permission(allowed, allowsInput)):
            if let pending = pendingTerminalReturn {
                pendingTerminalReturn = nil
                if allowed, pending.isCurrent { authorizedTerminalReturn = pending }
            }
            if !allowed, authorizedTerminalReturn != nil { authorizedTerminalReturn = nil }
            if remoteTerminalAllowed != allowed { remoteTerminalAllowed = allowed }
            let writable = allowed && (allowsInput ?? true)
            if remoteTerminalInputAllowed != writable { remoteTerminalInputAllowed = writable }
            if isGuestTerminal, !allowed, remoteTerminalRequested {
                closeTerminal()
            } else if !writable, creatingRemoteTerminalTab {
                finishTabCreation(error: L("Mac でターミナルの入力が許可されていません。"))
            }
        case let (true, .tabs(tabs, more, allowsCreation)):
            receiveRemoteTerminalTabs(tabs, more: more, allowsCreation: allowsCreation)
        case let (true, .tabCloseRejected(tabID)):
            if tabsAwaitingClosure.remove(tabID) != nil {
                remoteTabClosureError = L("Macでタブを閉じられませんでした。ターミナルの入力許可を確認してください。")
            }
        case let (true, .tabCreated(requestID, tabID)) where tabCreationRequest == requestID:
            guard let tabID, remoteTerminalTabs.contains(where: { $0.id == tabID }) else {
                finishTabCreation(error: L("Mac で新しいタブを開けませんでした。"))
                return
            }
            let select = selectCreatedTabOnReply
            finishTabCreation()
            if select { selectRemoteTerminalTab(tabID, userInitiated: false) }
        case let (true, .opened(id)) where id == terminalID && terminalState == .opening:
            GuestDiagnostics.record("viewer.terminal.opened")
            openTimeout?.cancel()
            terminalState = .active
        case let (true, .appearance(id, profile)) where id == terminalID && remoteTerminalAllowed:
            if remoteTerminalAppearance != profile { remoteTerminalAppearance = profile }
        case let (true, .output(id, bytes)) where id == terminalID && terminalState == .active:
            terminalDisplay.append(bytes)
        case let (true, .grid(id, columns, rows)) where id == terminalID:
            terminalDisplay.setGrid(columns: columns, rows: rows)
        case let (true, .ended(id, reason)) where id == terminalID:
            openTimeout?.cancel()
            terminalID = nil
            remoteTerminalAppearance = nil
            terminalState = .closed(Bundle.main.localizedString(forKey: reason, value: reason, table: nil))
        #if os(macOS)
        case (false, .requestPermission):
            publishTerminalPermission()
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
        case let (false, .openTab(id, tabID, columns, rows)):
            GuestDiagnostics.record("host.terminal.attach-request")
            attachLocalTerminalPeer(id: id, tabID: tabID, columns: columns, rows: rows)
        case let (false, .input(id, bytes)) where allowRemoteTerminalInput && id == localTerminalShareID && remoteTerminalAttached:
            attachedLocalTerminal?.sendInput(bytes)
        case let (false, .resize(id, columns, rows)) where allowRemoteTerminalInput && id == localTerminalShareID && remoteTerminalAttached:
            if attachedLocalTerminal?.resizeForPeer(columns: columns, rows: rows) == true {
                enqueue(.grid(id: id, columns: columns, rows: rows))
            }
        case let (false, .close(id)) where id == localTerminalShareID:
            detachLocalTerminalPeer()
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

    func setGuestTerminalAllowed(_ allowed: Bool) {
        setGuestTerminalAllowed(allowed, acceptsInput: guestTerminalInputConsent)
    }

    func setGuestTerminalAllowed(_ allowed: Bool, acceptsInput: Bool) {
        guard isGuestTerminal, !isConnectingToPeer, phase == .connected, terminalChannelReady,
              guestTerminalConsent != allowed || guestTerminalInputConsent != acceptsInput else { return }
        let wasAllowed = guestTerminalConsent
        guestTerminalConsent = allowed
        guestTerminalInputConsent = acceptsInput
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
        for terminal in localTerminals where !ids.contains(terminal.id) {
            terminal.onStateChange = nil
            terminal.onTitleChange = nil
        }
        localTerminals = terminals
        for terminal in terminals {
            let id = terminal.id
            terminal.onStateChange = { [weak self] state in
                self?.localTerminalChanged(id: id, state: state)
            }
            terminal.onTitleChange = { [weak self] in self?.publishLocalTerminalTabs() }
        }
        if let attachedLocalTerminal, !ids.contains(attachedLocalTerminal.id) {
            endLocalTerminalAttachment("接続先のターミナルが閉じました。")
        }
        publishLocalTerminalTabs(force: capacityChanged)
    }

    func setRemoteTerminalAllowed(_ allowed: Bool) {
        guard let peerFingerprint, let person = terminalPerson(for: peerFingerprint) else { return }
        setTerminalAllowed(allowed, for: person.id)
    }

    func setTerminalAllowed(_ allowed: Bool, for personID: UUID) {
        updateTerminalPeople { people in
            guard let person = people.firstIndex(where: { $0.id == personID }) else { return }
            people[person].permissionOverride = allowed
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
        guard identity?.registeredPeerFingerprints.contains(fingerprint) == true else { return }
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
            confirmedOwnTerminalDevices.remove(fingerprint)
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
        guard role == .mac, identity?.registeredPeerFingerprints.contains(fingerprint) == true,
              confirmedOwnTerminalDevices.insert(fingerprint).inserted else { return }
        updateTerminalPeople { people in
            TerminalPeopleStore.groupSameAccountDevice(fingerprint, confirmed: confirmedOwnTerminalDevices, in: &people)
        }
    }

    private func revokeTerminalAccountProof() {
        let livePerson = authenticatedIncomingTerminalPeer.flatMap(terminalPerson(for:))
        let dependsOnProof = livePerson?.sharesAppleAccount == true && livePerson?.permissionOverride == nil
        if incomingCloudAccount == .bound || incomingCloudAccount == .checking || dependsOnProof {
            displayObserver = nil
            pendingDisplayCheck = nil
            if registeredScreenDisplayID != nil { setRegisteredScreenDisplay(nil) }
            incomingCloudAccount = .revoked
        }
        confirmedOwnTerminalDevices.removeAll()
        refreshTerminalPeople()
    }

    func refreshTerminalPeople() {
        updateTerminalPeople { _ in }
    }

    private func restoreDeviceListHistory(for identity: PairingIdentity) {
        let migrationKey = cloudLocationKey + ".deviceListMigrated." + identity.fingerprint
        guard !cloudPreferences.bool(forKey: migrationKey) else { return }
        // Older versions wrote this shared Mac route after a successful connection and kept it even after removal.
        let connectedShares = Set(outgoingMacShares.keys).subtracting(identity.retiredPairings.keys)
        var restored = Set<String>()
        var checkedAllRoutes = true
        for device in terminalPeople.flatMap(\.devices) where device.isListed != true {
            if connectedShares.contains(device.id) {
                restored.insert(device.id)
            } else {
                do {
                    if try pushRouteStore.route(for: device.id, direction: .incoming) != nil { restored.insert(device.id) }
                } catch {
                    checkedAllRoutes = false // Retry after Keychain becomes available.
                }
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

    private func updateTerminalPeople(_ change: (inout [TerminalPerson]) -> Void) {
        guard role == .mac else { return }
        let registeredPeers = identity?.registeredPeerFingerprints ?? []
        let registered = Set(registeredPeers)
        confirmedOwnTerminalDevices.formIntersection(registered)
        let people = terminalPeopleStore.update { people in
            let knownDevices = Set(people.flatMap { $0.devices.map(\.id) })
            for fingerprint in registeredPeers where !knownDevices.contains(fingerprint) {
                let discoveredName = personalDevices.first(where: { $0.id == fingerprint })?.name
                let name = discoveredName.flatMap(TerminalPerson.normalizedName) ?? ""
                people.append(TerminalPerson(device: .init(id: fingerprint, name: name)))
            }
            change(&people)
        }
        let visiblePeople = people.compactMap { person -> TerminalPerson? in
            var visible = person
            visible.devices.removeAll { !registered.contains($0.id) }
            visible.sharesAppleAccount = visible.devices.contains { confirmedOwnTerminalDevices.contains($0.id) }
            return visible.devices.isEmpty ? nil : visible
        }
        if terminalPeople != visiblePeople { terminalPeople = visiblePeople }
        let preference = peerFingerprint.flatMap { peer in
            terminalPerson(for: peer).map { person in
                person.devices.first(where: { $0.id == peer })?.terminalEnabled ?? person.terminalAllowed
            }
        } ?? false
        if remoteTerminalPreference != preference { remoteTerminalPreference = preference }
        updateRemoteTerminalAuthorization()
    }

    private func terminalPerson(for fingerprint: String) -> TerminalPerson? {
        terminalPeople.first { $0.devices.contains { $0.id == fingerprint } }
    }

    private func updateRemoteTerminalAuthorization() {
        let services = authenticatedIncomingTerminalPeer.map(receiverServices(for:)) ?? ReceiverServices()
        let available = phase == .connected && canShareLocalTerminal && incomingCloudAccount != .revoked
        let permitted = available && (isGuestTerminal ? guestTerminalAllowed : services.terminalEnabled)
        let writable = permitted && (isGuestTerminal ? guestTerminalInputConsent : services.terminalInputAllowed)
        guard allowRemoteTerminal != permitted || allowRemoteTerminalInput != writable else { return }
        allowRemoteTerminal = permitted
        allowRemoteTerminalInput = writable
        if !isConnectingToPeer, terminalChannelReady { publishTerminalPermission() }
        if !permitted { endLocalTerminalAttachment("接続先の Mac で操作許可を解除しました。") }
        else if !writable, let terminal = attachedLocalTerminal {
            terminal.restoreLocalGrid()
            sendReadOnlyTerminalGrid(terminal)
        }
        publishLocalTerminalTabs(force: true)
    }

    private func publishTerminalPermission() {
        enqueue(.permission(allowRemoteTerminal, allowsInput: allowRemoteTerminalInput))
    }

    func terminalDeviceAwaitsAccountConfirmation(_ fingerprint: String) -> Bool {
        terminalPerson(for: fingerprint)?.terminalAllowed == true && !terminalAccessAllowed(for: fingerprint)
    }

    private func terminalAccessAllowed(for fingerprint: String) -> Bool {
        guard let person = terminalPerson(for: fingerprint) else { return false }
        if let choice = person.permissionOverride { return choice }
        return confirmedOwnTerminalDevices.contains(fingerprint) ||
            (person.sharesAppleAccount && person.devices.contains { $0.id == fingerprint && $0.manuallyAssigned })
    }

    private func localTerminalChanged(id: UUID, state: TerminalState) {
        if case let .closed(reason) = state, attachedLocalTerminal?.id == id {
            endLocalTerminalAttachment(reason)
        }
        publishLocalTerminalTabs()
    }

    private func publishLocalTerminalTabs(force: Bool = false) {
        guard role == .mac, !isConnectingToPeer, terminalChannelReady,
              remoteRequestedTerminalTabs else { return }
        let allowed = allowRemoteTerminal && canShareLocalTerminal
        let allowsCreation = canManageLocalTerminalTabs && workspaceHasCapacity
        let tabs = allowed
            ? localTerminals.filter { $0.state == .active }.map { TerminalTabInfo(id: $0.id, number: $0.number, title: $0.title) }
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
    }

    private func relayLocalTerminalOutput(_ bytes: Data) -> Bool {
        guard let id = localTerminalShareID else { return false }
        if snapshotTask != nil {
            // Freeze the local parser at the join point. Bytes produced while
            // it serializes are appended exactly once after the snapshot.
            guard duringSnapshot.count + bytes.count <= 128 * 1024 else {
                endLocalTerminalAttachment("画面更新が多いため参加できませんでした。もう一度開いてください。")
                return false
            }
            duringSnapshot.append(bytes)
            return true
        }
        if remoteTerminalAttached { enqueueBytes(bytes, id: id, outgoingFromHost: true) }
        return false
    }

    private func sendReadOnlyTerminalGrid(_ terminal: LocalTerminalSession) {
        guard !allowRemoteTerminalInput, attachedLocalTerminal === terminal, let id = localTerminalShareID else { return }
        enqueue(.grid(id: id, columns: terminal.localGrid.columns, rows: terminal.localGrid.rows))
    }

    private func attachLocalTerminalPeer(id: UUID, tabID: UUID, columns: Int, rows: Int) {
        guard allowRemoteTerminal, canShareLocalTerminal, localTerminalShareID == nil else {
            enqueue(.ended(id: id, reason: "接続先の Mac で相手の操作を許可してください。"))
            return
        }
        guard let terminal = localTerminals.first(where: { $0.state == .active && $0.id == tabID }) else {
            enqueue(.ended(id: id, reason: "接続先のターミナルが開いていません。"))
            return
        }
        localTerminalShareID = id
        attachedLocalTerminal = terminal
        guard !allowRemoteTerminalInput || terminal.resizeForPeer(columns: columns, rows: rows), localTerminalShareID == id else {
            if localTerminalShareID == id { endLocalTerminalAttachment("Mac のターミナルのサイズを変更できませんでした。") }
            return
        }
        terminal.holdOutputIfNeeded = { [weak self] bytes in self?.relayLocalTerminalOutput(bytes) ?? false }
        terminal.onLocalGridChange = { [weak self, weak terminal] in
            if let terminal { self?.sendReadOnlyTerminalGrid(terminal) }
        }
        sendReadOnlyTerminalGrid(terminal)
        terminalProfileChanges = terminalProfiles.$profile.removeDuplicates().sink { [weak self] profile in
            guard let self, self.localTerminalShareID == id, self.allowRemoteTerminal else { return }
            self.enqueue(.appearance(id: id, profile: profile))
        }
        snapshotTask = Task { [weak self, weak terminal] in
            guard let self, let terminal else { return }
            do {
                let snapshot = try await terminal.display.snapshot()
                guard !Task.isCancelled, self.localTerminalShareID == id else { return }
                self.snapshotTask = nil
                self.remoteTerminalAttached = true
                self.enqueue(.opened(id: id))
                self.enqueueBytes(snapshot, id: id, outgoingFromHost: true)
                guard self.localTerminalShareID == id else { return }
                let tail = self.duringSnapshot
                self.duringSnapshot = Data()
                terminal.display.append(tail)
                if self.localTerminalShareID == id { self.enqueueBytes(tail, id: id, outgoingFromHost: true) }
            } catch {
                guard !Task.isCancelled, self.localTerminalShareID == id else { return }
                self.endLocalTerminalAttachment("Mac の画面を取得できませんでした。再度開いてください。")
            }
        }
    }

    private func detachLocalTerminalPeer() {
        terminalProfileChanges = nil
        guard let terminal = attachedLocalTerminal else { return }
        attachedLocalTerminal = nil
        terminal.holdOutputIfNeeded = nil
        terminal.onLocalGridChange = nil
        snapshotTask?.cancel()
        snapshotTask = nil
        remoteTerminalAttached = false
        if let id = localTerminalShareID { discardQueuedTerminalOutput(for: id) }
        localTerminalShareID = nil
        let tail = duringSnapshot
        duringSnapshot = Data()
        terminal.display.append(tail)
        terminal.restoreLocalGrid()
    }

    private func discardQueuedTerminalOutput(for id: UUID) {
        var discardedBytes = 0
        outbox.removeAll { frame in
            switch frame {
            case let .output(attachmentID, _), let .grid(attachmentID, _, _), let .appearance(attachmentID, _):
                guard attachmentID == id else { return false }
                discardedBytes += frameCost(frame)
                return true
            default: return false
            }
        }
        queuedBytes -= discardedBytes
    }

    private func endLocalTerminalAttachment(_ reason: String) {
        guard let id = localTerminalShareID else { return }
        detachLocalTerminalPeer()
        enqueue(.ended(id: id, reason: reason))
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
        case let .output(_, bytes), let .input(_, bytes): return bytes.count + 128
        case let .tabs(tabs, _, _): return tabs.reduce(128) { $0 + $1.title.utf8.count * 2 + 128 }
        default: return 1024
        }
    }

    private func enqueue(_ frame: TerminalFrame) {
        guard terminalChannelReady else { return }
        let cost = frameCost(frame)
        guard queuedBytes + cost <= 1_048_576, outbox.count < 2048 else {
            failTerminal(L("送信が追いつかず共有を終了しました。"), allowRecovery: true)
            return
        }
        outbox.append(frame)
        queuedBytes += cost
        guard writer == nil else { return }
        writer = Task { [weak self] in
            guard let self else { return }
            // One writer preserves byte order across the asynchronous WebKit bridge.
            while !Task.isCancelled && !self.outbox.isEmpty {
                let frame = self.outbox.removeFirst()
                self.queuedBytes -= self.frameCost(frame)
                do {
                    let submitted = try await self.transport.sendTerminal(frame)
                    if !submitted, !Task.isCancelled, case let .createTab(requestID) = frame,
                       self.tabCreationRequest == requestID {
                        self.finishTabCreation(error: L("Mac への接続を復旧中です。接続が戻ったらタブを追加し直してください。"))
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
        remoteTerminalAllowed = false
        remoteTerminalInputAllowed = false
        guestTerminalConsent = false
        guestTerminalInputConsent = true
        remoteAllowsTabCreation = false
        #if os(macOS)
        allowRemoteTerminal = false
        allowRemoteTerminalInput = false
        remoteRequestedTerminalTabs = false
        createdTabsByRequest.removeAll()
        lastPublishedTerminalTabs = nil
        detachLocalTerminalPeer()
        if isGuestTerminal { onEndGuestTerminals?() }
        #endif
        terminalID = nil
        remoteTerminalRequested = false
        remoteTerminalAppearance = nil
        remoteTerminalTabsAvailable = false
        remoteTerminalTabs = []
        selectedRemoteTerminalTabID = nil
        pendingRemoteTerminalTabs.removeAll()
        preferredTerminalTabOnReconnect = nil
        pendingRemoteTerminalTabIDs.removeAll()
        terminalState = .idle
        terminalDisplay.reset()
    }
}

extension SessionModel {
    private struct QueuedWithdrawal: Codable, Equatable {
        enum Operation: String, Codable { case publish, consume }
        let operation: Operation
        let location: CloudSignalLocation
        let notice: SharedPairingWithdrawal
    }

    private var queuedWithdrawals: [QueuedWithdrawal] {
        get {
            guard let data = cloudPreferences.data(forKey: cloudLocationKey + ".withdrawals") else { return [] }
            return (try? JSONDecoder().decode([QueuedWithdrawal].self, from: data)) ?? []
        }
        set {
            let key = cloudLocationKey + ".withdrawals"
            if newValue.isEmpty { cloudPreferences.removeObject(forKey: key) }
            else if let data = try? JSONEncoder().encode(newValue) { cloudPreferences.set(data, forKey: key) }
        }
    }

    private func sharedPeers(at location: CloudSignalLocation) -> Set<String> {
        let registered = Set(registeredPeerFingerprints)
        let bound = registered.intersection(verifiedSharePeers.first { $0.location == location }?.fingerprints ?? [])
        guard location.isOwner else { return bound.intersection([location.ownerFingerprint]) }
        guard location.ownerFingerprint == ownFingerprint else { return [] }
        return bound
    }

    private func queueSharedWithdrawal(of fingerprint: String) {
        guard let identity, sharedWithdrawalStore != nil else { return }
        for location in Set(acceptedOutgoingShares) where sharedPeers(at: location).contains(fingerprint) {
            do {
                let notice = try identity.signSharedWithdrawal(to: fingerprint, owner: location.ownerFingerprint)
                enqueueWithdrawal(.init(operation: .publish, location: location, notice: notice))
            } catch { cloudSharingStatus = error.localizedDescription }
        }
    }

    private func enqueueWithdrawal(_ item: QueuedWithdrawal) {
        if !queuedWithdrawals.contains(item) { queuedWithdrawals.append(item) }
    }

    func stopSharedWithdrawalSync() {
        for task in sharedWithdrawalTasks { task.cancel() }
        sharedWithdrawalTasks.removeAll()
    }

    func refreshSharedWithdrawalSync() {
        stopSharedWithdrawalSync()
        guard outgoingPeerFingerprint == nil, !isGuestTerminal, personalDiscovery.isActive, let sharedWithdrawalStore else { return }
        // Refresh one batch per accepted zone, independent of terminal/media traffic and other accounts.
        for location in Set(acceptedOutgoingShares) {
            guard !sharedPeers(at: location).isEmpty || queuedWithdrawals.contains(where: { $0.location == location }) else { continue }
            sharedWithdrawalTasks.append(Task { [weak self] in
                while !Task.isCancelled {
                    guard let delay = await self?.syncSharedWithdrawals(at: location, store: sharedWithdrawalStore) else { return }
                    do { try await Task.sleep(for: delay) } catch { return }
                }
            })
        }
    }

    private func syncSharedWithdrawals(at location: CloudSignalLocation,
                                       store: any SharedPairingWithdrawalStore) async -> Duration? {
        guard let identity, acceptedOutgoingShares.contains(location), !Task.isCancelled else { return nil }
        var retry = false
        for item in queuedWithdrawals where item.location == location {
            guard !Task.isCancelled else { return nil }
            do {
                switch item.operation {
                case .publish:
                    // Repair a local removal interrupted between persisting this intent and deleting the key.
                    let peer = item.notice.slot.recipient
                    if identity.sharedWithdrawalSlot(for: peer, owner: location.ownerFingerprint, outgoing: true) == item.notice.slot {
                        await withdrawRegistration(peer, announceToAccount: false)
                    }
                    try Task.checkCancellation()
                    try await store.publish(item.notice, at: location)
                case .consume:
                    if identity.verifiesSharedWithdrawal(item.notice, owner: location.ownerFingerprint) {
                        await withdrawRegistration(item.notice.slot.sender, announceToAccount: false)
                    }
                    try Task.checkCancellation()
                    try await store.consume(item.notice, at: location)
                }
                try Task.checkCancellation()
                queuedWithdrawals.removeAll { $0 == item }
            } catch { retry = true }
        }
        guard !Task.isCancelled, acceptedOutgoingShares.contains(location) else { return nil }
        let slots = Set(sharedPeers(at: location).compactMap {
            identity.sharedWithdrawalSlot(for: $0, owner: location.ownerFingerprint, outgoing: false)
        })
        if !slots.isEmpty {
            do {
                for notice in try await store.notices(for: Array(slots), at: location) {
                    guard !Task.isCancelled, acceptedOutgoingShares.contains(location) else { return nil }
                    let peer = notice.slot.sender
                    guard slots.contains(notice.slot), sharedPeers(at: location).contains(peer),
                          identity.verifiesSharedWithdrawal(notice, owner: location.ownerFingerprint) else { continue }
                    let receipt = QueuedWithdrawal(operation: .consume, location: location, notice: notice)
                    enqueueWithdrawal(receipt)
                    await withdrawRegistration(peer, announceToAccount: false)
                    try Task.checkCancellation()
                    try await store.consume(notice, at: location)
                    try Task.checkCancellation()
                    queuedWithdrawals.removeAll { $0 == receipt }
                }
            } catch { retry = true }
        }
        guard !sharedPeers(at: location).isEmpty || queuedWithdrawals.contains(where: { $0.location == location }) else {
            return nil
        }
        return cloudPollInterval ?? (retry ? .seconds(60) : .seconds(30))
    }
}

extension SessionModel {
    var canSetUpPush: Bool {
        !isGuestTerminal && outgoingPeerFingerprint == nil && (phase == .idle || phase == .ended) &&
            !registrationBusy && !cloudBusy && !pushBusy && !cloudSharingBusy && personalPairing == nil && !personalDiscoveryBusy
    }

    func updatePushDeviceToken(_ data: Data, environment: String = "sandbox") {
        let token = APNSGateway.hexToken(data)
        guard !token.isEmpty, environment == "sandbox" || environment == "production" else {
            reportPushRegistrationFailure(APNSGatewayError.invalidToken)
            return
        }
        guard token != pushRegistration?.token || environment != pushRegistration?.environment else { return }
        pushRegistration = (token, environment)
        pushDeviceTokenAvailable = true
        if role == .mac && !joiningRegistration { clearPushPairingQR() }
        let directions: [APNSRoute.Direction] = role == .mac ? [.incoming, .outgoing] : [.outgoing]
        let stale = registeredPeerFingerprints.contains { fingerprint in
            directions.contains { direction in
                guard let route = try? pushRouteStore.route(for: fingerprint, direction: direction),
                      direction == .incoming || route.usesBilateralPush else { return false }
                return !route.matchesLocal(token: token, environment: environment)
            }
        }
        let destinationID = APNSGateway.diagnosticDestinationID(token: token, environment: environment)
        pushProgress.recordRegistration(stale ? .tokenRegisteredWithStaleRoute : .tokenRegistered, destinationID: destinationID)
        GuestDiagnostics.record("push.registration.route topic=\(role.pushTopic) environment=\(environment)")
        if stale {
            pushStatus = role == .mac ? L("この Mac の通知トークンが変わりました。接続する端末で新しい登録 QR を読み取ってください。") :
                L("この端末の通知トークンが変わりました。Mac の登録 QR をもう一度読み取ってください。")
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
        pushProgress.recordRegistration(.failed(.registration))
        pushRegistration = nil
        for offer in pushOffersAwaitingRegistration {
            pushProgress.record(.failed(.registration), for: offer.progressID)
        }
        pushOffersAwaitingRegistration.removeAll()
        pushDeviceTokenAvailable = false
        if role == .mac && !joiningRegistration { clearPushPairingQR() }
        pushStatus = L("APNs の端末登録に失敗しました。\(reason.localizedDescription)")
    }

    func usePushRegistration(from setup: SessionModel) {
        pushRegistration = setup.pushRegistration
        pushDeviceTokenAvailable = pushRegistration != nil
    }

    func clearPushPairingQR() {
        if registrationInvite != nil || registrationBusy { cancelKeyRegistration() }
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
        try makeKeyInvite(mode: .guest, guestCode: guestCode, method: method)
    }

    func openGuestKeyChannel(_ invite: KeyExchangeInvite, notice: KeyExchangeNotice) async throws -> KeyExchangeChannel {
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
    func joinMacRegistrationCode(_ code: String) async -> Bool {
        await joinMacRegistration(code.trimmingCharacters(in: .whitespacesAndNewlines), method: .code)
    }

    private func joinMacRegistration(_ value: String, method: KeyRegistrationMethod) async -> Bool {
        guard canSetUpPush, let identity else { return false }
        cancelKeyRegistration()
        do {
            let invite = try KeyExchangeBridge.readInvite(value, mode: .registration, method: method)
            guard invite.ownerCode != identity.pairingCode else { throw APNSGatewayError.wrongDevice }
            guard invite.supportsBilateralPush || invite.supportsDirectChannel else {
                throw APNSGatewayError.requiresReregistration
            }
            scheduleRegistrationExpiry(invite)
            return await runRegistration(invite, identity: identity, notice: nil)
        } catch APNSGatewayError.invalidQR where method == .code {
            if value.hasPrefix(KeyRegistrationMethod.code.prefix(for: .guest)) {
                registrationError = L("これはゲスト接続用のコードです。「ゲストとして接続」で「招待コード」を選んで貼り付けてください。")
            } else {
                registrationError = L("招待コードを読み取れません。接続先の Mac で発行した招待コードを貼り付けてください。")
            }
            return false
        } catch APNSGatewayError.expired where method == .code {
            registrationError = L("招待コードの有効期限が切れました。接続先の Mac で新しいコードを発行してください。")
            return false
        } catch APNSGatewayError.wrongDevice where method == .code {
            registrationError = L("この Mac 自身の招待コードです。接続先の Mac で発行したコードを使ってください。")
            return false
        } catch {
            registrationError = error.localizedDescription
            return false
        }
    }

    func receiveRegistrationNotice(_ notice: KeyExchangeNotice) async {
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
        guard role == .mac, canSetUpPush, let identity, let invite = registrationInvite, invite.accepts(notice) else { return }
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
            self.registrationError = invite.method == .code ? L("招待コードの有効期限が切れました。Mac で新しいコードを発行してください。") :
                L("登録 QR の有効期限が切れました。Mac で新しい QR を表示してください。")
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
        let answer = try identity.sealEnrollment(peer.message, to: peer.peerCode,
                                                 context: invite.encryptionContext(attempt: attempt, reply: true))
        let request = try APNSGateway.bilateralReplyRequest(answer, session: attempt, expires: invite.expires,
                                                            route: peer.route, identity: identity, enrollmentPeer: peer.peerCode)
        try commitRegistration(peer.route, code: peer.peerCode, identity: identity, deadline: invite.expires, name: peer.name)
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
        for try await peer in replies {
            try Task.checkCancellation()
            guard pushRegistration?.token == local.token, pushRegistration?.environment == local.environment else {
                throw APNSGatewayError.invalidToken
            }
            try commitRegistration(peer.route, code: invite.ownerCode, identity: identity, deadline: invite.expires, name: peer.name)
            GuestDiagnostics.record("push.enrollment.peer.stored")
            return
        }
        throw CancellationError()
    }

    func receiveBilateralRegistration(_ info: [AnyHashable: Any]) async -> Bool {
        guard let pending = pendingPushEnrollment, let identity,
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
        try commitRegistration(reply.route, code: reply.peerCode, identity: identity, deadline: invite.expires, name: reply.name)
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
        try commitRegistration(peer.route, code: invite.ownerCode, identity: identity, deadline: invite.expires, name: peer.name)
        try await channel.send("register.done")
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

    private func commitRegistration(_ route: APNSRoute, code: String, identity: PairingIdentity, deadline: Date, name: String? = nil) throws {
        guard deadline > .now else { throw APNSGatewayError.expired }
        let direction = try route.direction
        let previous = try pushRouteStore.route(for: route.peerFingerprint, direction: direction)
        try pushRouteStore.save(route)
        do {
            try identity.pair(with: code)
        } catch {
            if let previous { try pushRouteStore.save(previous) }
            else { try pushRouteStore.remove(for: route.peerFingerprint, direction: direction) }
            throw error
        }
        peerFingerprint = identity.peerFingerprint
        if let name { cloudPreferences.set(name, forKey: cloudLocationKey + ".deviceName." + route.peerFingerprint) }
        #if os(macOS)
        if direction == .incoming { addToDeviceList([route.peerFingerprint]) }
        if let name { rememberTerminalDeviceName(name, for: route.peerFingerprint) }
        #endif
        error = nil
    }

    func makePhonePushPairingQR() {
        guard role == .phone, canSetUpPush, let identity else { return }
        do {
            guard let local = pushRegistration else { throw APNSGatewayError.invalidToken }
            pushPairingQR = try APNSGateway.phoneQR(identity: identity, token: local.token, environment: local.environment)
            pushStatus = L("この QR を接続先の Mac で読み取ってください。")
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
            error = nil
            pushPairingQR = result.replyQR
            pushStatus = role == .mac ? L("この Mac の返信 QR を同じ iPhone で読み取ってください。") :
                L("Mac を登録しました。APNs で接続できます。")
            pauseCloudListener()
            armCloudListener()
        } catch {
            clearPushPairingQR()
            pushStatus = error.localizedDescription
        }
    }

    private func storedPushRoute(to fingerprint: String, direction: APNSRoute.Direction) throws -> APNSRoute? {
        guard registeredPeerFingerprints.contains(fingerprint) else { return nil }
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

    enum OutgoingSignalingMethod { case push, cloud }

    private static let preferPushKey = "connection.preferPush"

    var prefersAPNsOverICloud: Bool {
        get { cloudPreferences.bool(forKey: Self.preferPushKey) }
        set {
            guard newValue != prefersAPNsOverICloud else { return }
            objectWillChange.send()
            cloudPreferences.set(newValue, forKey: Self.preferPushKey)
        }
    }

    func preferredOutgoingSignaling(for fingerprint: String) -> OutgoingSignalingMethod? {
        if outgoingCloudRoute(for: fingerprint) != nil {
            if prefersAPNsOverICloud, (try? usableOutgoingPushRoute(to: fingerprint)) != nil {
                return .push
            }
            return .cloud
        }
        do {
            return try storedPushRoute(to: fingerprint, direction: .outgoing) != nil ? .push : nil
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func canConnectUsingPush(to fingerprint: String) -> Bool {
        (try? pushRoute(to: fingerprint, direction: .outgoing)) != nil
    }

    func connectUsingPush(to fingerprint: String, startedAt: ContinuousClock.Instant = .now,
                          retryIntervals: [Duration] = []) async {
        guard !isGuestTerminal, let identity, phase == .idle || phase == .ended else { return }
        if phase == .ended { await reset() }
        guard canChangeCloudConnection else { return }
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
            usesPushSignaling = true
            connectionProgress = ConnectionProgress(method: .push, usesSTUN: useSTUN)
            pushConnectStartedAt = startedAt
            pushStatus = L("接続を準備しています")
            await prepareOffer()
            guard attempt == generation else { return }
            guard phase == .awaitingAnswer, let expires = manualOfferDeadline, let offerID else {
                pushProgress.record(.failed(.prepareOffer), for: progressID)
                pushStatus = error ?? L("Offer を作成できませんでした。")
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
            pushStatus = L("接続要求を送っています")
            advanceConnectionProgress(to: .sendingOffer)
            pushProgress.record(.sendingPushOffer, for: progressID)
            GuestDiagnostics.record("push.offer.send session=\(offerID) attempt=\(progressID)")
            try await sendRegisteredOffer(signal, expires: expires, route: route, identity: identity, progressID: progressID)
            guard attempt == generation else { return }
            GuestDiagnostics.record("push.offer.accepted durationMs=\(Self.elapsedPushMS(since: sent))")
            if phase == .awaitingAnswer {
                pushProgress.record(.waitingForAnswer, for: progressID)
                pushStatus = L("Mac の応答を待っています")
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
        let receipt = try await sendPushSignal(signal, expires, route, identity)
        pushProgress.recordDeliveryID(receipt, for: progressID)
    }

    /// A push never replaces an active session. Only registered keys with current QR routes can start one.
    func receivePushSignal(_ signal: String, receivedAt: Date = .now) async -> Bool {
        guard role == .mac, !isGuestTerminal else { return false }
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
        guard role == .mac, !isGuestTerminal, signal.utf8.count <= 4096,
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
        if canRejectIncomingPushOffer(matching: signal) { await reset() }
    }

    private func processPushOffer(_ signal: String, receivedAt: Date, progressID: UUID) async -> Bool {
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
                                    " sharing=\(cloudSharingBusy) pairing=\(personalPairing != nil) discovery=\(personalDiscoveryBusy)")
            return false
        }
        guard let identity else {
            pushProgress.record(.failed(.identity), for: progressID)
            GuestDiagnostics.record("push.offer.identity-unavailable")
            return false
        }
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
        let offer: (sdp: String, id: UUID, deadline: Date)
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
        if phase == .ended {
            generation = UUID()
            clearConnectionDetails()
            phase = .idle
        }
        let attempt = generation
        activePushProgressID = progressID
        pushProgress.record(.offerVerified, for: progressID)
        pauseCloudListener()
        usesPushSignaling = true
        pushBusy = true
        incomingPushExchange = IncomingPushExchange(id: offer.id, peerFingerprint: fingerprint, receivedAt: receivedAt,
                                                    generation: attempt, signalDigest: digest)
        pushStatus = L("接続の応答を準備しています")
        GuestDiagnostics.record("push.offer.verified session=\(offer.id) attempt=\(progressID)")
        let verified = ContinuousClock.now
        do {
            try await answerVerifiedOffer(sdp: offer.sdp, id: offer.id, identity: identity, stun: configuredSTUN())
            guard attempt == generation else { return false }
            guard phase == .connecting else {
                pushProgress.record(.cancelled, for: progressID)
                incomingPushExchange?.answer = .cancelled(at: .now)
                return false
            }
            GuestDiagnostics.record("push.answer.prepared durationMs=\(Self.elapsedPushMS(since: verified))")
            pushStatus = L("接続の応答を送っています")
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
