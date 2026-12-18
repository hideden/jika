import CloudKit
import Combine
import Foundation

/// Only describes a previously visible tool. The next connection must authenticate
/// again and obtain its own screen or terminal grant before displaying it.
struct ViewerResumeTarget: Codable, Hashable {
    enum Tool: String, Codable { case screen, terminal }
    let fingerprint: String
    let tool: Tool
    let source: Date
    var terminalTabID: UUID?
    let connectionID: UUID?
}

@MainActor
final class OutgoingConnections: ObservableObject {
    struct Target: Identifiable {
        let id: String
        let name: String
        let registered: Bool
        let canConnectUsingCloud: Bool
    }

    struct Link: Identifiable {
        let id: String
        fileprivate(set) var fallbackName: String
        let model: SessionModel
        @MainActor var name: String { model.peerDisplayName ?? fallbackName }
    }

    struct LocalDiscovery {
        let availableRoutes: @MainActor () -> [LocalDirectRoute]
        let connect: @MainActor (Link, LocalDirectRoute) async throws -> Bool
        var shouldRecheckLAN: @MainActor () -> Bool = { false }
        var refreshLAN: @MainActor () async -> Void = {}

        static var current: Self? {
            Self(availableRoutes: {
                     var routes: [LocalDirectRoute] = []
                     #if os(iOS)
                     if HotspotDirectConnectionPreference.isEnabled && HotspotSignaling.hasActiveBridge { routes.append(.hotspot) }
                     #endif
                     if !LANConnectionMonitor.shared.allowedInterfaces.isEmpty { routes.append(.sameNetwork) }
                     return routes
                 }, connect: { link, route in
                     let connection = try await HotspotSignaling.connect(to: link.id, route: route)
                     defer { connection.cancel() }
                     try Task.checkCancellation()
                     let addresses = try connection.iceAddresses()
                     return await link.model.connectUsingLocal(to: link.id, addresses: addresses, route: route) { offer in
                         try await connection.exchange(offer) { link.model.localOfferDidSend(offer) }
                     }
                 }, shouldRecheckLAN: {
                     LANConnectionMonitor.shared.rules.hasActiveRules
                 }, refreshLAN: { await LANConnectionMonitor.shared.refresh() })
        }
    }

    let setup: SessionModel
    #if os(iOS)
    // Keep only the sealed payload while the app is locked or starting up.
    struct AlertTap: Equatable {
        let kind: String
        let signal: String

        init?(_ info: [AnyHashable: Any]) {
            guard let kind = info["kind"] as? String, kind.hasPrefix("terminal-"),
                  let signal = info["s"] as? String, !signal.isEmpty, signal.utf8.count <= 3000 else { return nil }
            self.kind = kind
            self.signal = signal
        }
    }
    // A tap is an event. Observing and clearing the same @Published value
    // from SwiftUI's onChange can drop the next tap in the same frame.
    // Keep the latest payload for cold launch and app unlock as well.
    let terminalAlertTaps = PassthroughSubject<Void, Never>()
    var pendingAlertTap: AlertTap? {
        didSet { if pendingAlertTap != nil { terminalAlertTaps.send() } }
    }

    func followTerminalAlert(_ tap: AlertTap) -> APNSGateway.TerminalAlert? {
        guard !clientAway else { return nil }
        setup.reloadIdentityIfUnavailable()
        guard let notice = setup.verifiedTerminalAlert(signal: tap.signal, kind: tap.kind),
              let link = selectLink(to: notice.sender) else { return nil }
        checkedColdStart = true
        let previous = savedTool?.fingerprint == link.id ? savedTool?.connectionID : nil
        forgetVisibleTool()
        guard let tab = notice.tab else {
            // The destination is scoped to this particular pairing. Reuse a live
            // link, or open its dashboard once, without reviving a previous tool.
            guard notice.action != nil, connect(to: link.id)?.model === link.model else { return nil }
            return notice
        }
        if link.model.phase != .connected {
            let target = ViewerResumeTarget(fingerprint: link.id, tool: .terminal, source: .now,
                                            terminalTabID: tab, connectionID: previous)
            restoringTool = target
            beginToolRecovery(target, on: link)
        } else if !link.model.terminalChannelReady, let source = link.model.connectedAt {
            Task { await link.model.recoverTerminalChannel(tab: tab, source: source) }
        }
        return notice
    }
    #endif
    #if os(macOS)
    enum TerminalLinkEvent { case interrupted, ended }
    var onWorkspaceTerminalEvent: ((Link, TerminalLinkEvent) -> Void)?
    var onLiveTerminalAlert: ((Link, TerminalNotice) -> Void)?

    func reconnectWorkspaceTerminal(on link: Link, replacing connectionID: UUID?, shell: UUID) {
        guard isCurrent(link) else { return }
        if link.model.phase == .connected {
            if !link.model.terminalChannelReady, let source = link.model.connectedAt {
                Task { await link.model.recoverTerminalChannel(tab: shell, source: source) }
            } else if link.model.remoteTerminalAllowed {
                link.model.requestWorkspaceCatalogIfNeeded()
            }
            return
        }
        guard let method = automaticMethod(for: link.id) else {
            link.model.reportLocalSignalingFailure(URLError(.notConnectedToInternet))
            return
        }
        let previous = BackgroundLink(terminalTabID: shell, terminalConnectionStart: nil,
                                      screenConnectionStart: nil, connectionID: connectionID)
        _ = startConnection(to: link.id, using: method, recovering: previous)
    }
    #endif
    private let localDiscovery: LocalDiscovery?
    @Published private(set) var links: [Link] = []
    private var setupChanges: AnyCancellable?
    private var accountChanges: AnyCancellable?
    private var routeChanges: AnyCancellable?
    private var lanChanges: AnyCancellable?
    private var linkChanges: [String: Set<AnyCancellable>] = [:]
    @Published private var scheduledStarts: [String: SessionModel.OutgoingSignalingMethod] = [:]
    private var startTasks: [String: Task<Void, Never>] = [:]
    private var disconnecting: Set<String> = []
    private var reconciling = false
    private struct BackgroundLink {
        let terminalTabID: UUID?
        let terminalConnectionStart: Date?
        let screenConnectionStart: Date?
        let connectionID: UUID?
        var attemptedTerminalRepair = false
        var visibleTarget: ViewerResumeTarget?

        @MainActor func prepare(_ model: SessionModel) {
            model.preferredTerminalTabOnReconnect = terminalTabID
            model.pendingTerminalReturn = terminalConnectionStart.map { PeerToolReturnPermission(source: $0) }
            model.pendingScreenReturn = screenConnectionStart.map { PeerToolReturnPermission(source: $0) }
            model.replacingConnectionID = connectionID
        }
    }
    private var backgroundLinks: [String: BackgroundLink] = [:]
    private var clientAway = false
    private var resumeDeadline: ContinuousClock.Instant?
    private static let visibleToolKey = "viewer.visibleRegisteredTool.v1"
    private let resumePreferences: UserDefaults?
    private var savedTool: ViewerResumeTarget? {
        didSet {
            guard savedTool != oldValue, let resumePreferences else { return }
            if let savedTool, let data = try? JSONEncoder().encode(savedTool) {
                resumePreferences.set(data, forKey: Self.visibleToolKey)
            } else {
                resumePreferences.removeObject(forKey: Self.visibleToolKey)
            }
        }
    }
    private var checkedColdStart = false
    private var restoringTool: ViewerResumeTarget?
    private var restoreRetry: Task<Void, Never>?
    @Published private(set) var retryingVisibleToolFor: String?

    init(setup: SessionModel? = nil, localDiscovery: LocalDiscovery? = .current,
         resumePreferences: UserDefaults? = nil) {
        self.setup = setup ?? SessionModel()
        self.localDiscovery = localDiscovery
        self.resumePreferences = resumePreferences
        if let data = resumePreferences?.data(forKey: Self.visibleToolKey) {
            savedTool = try? JSONDecoder().decode(ViewerResumeTarget.self, from: data)
        }
        lanChanges = LANConnectionMonitor.shared.$allowedInterfaces
            .removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
        setupChanges = self.setup.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.scheduleLinkReconciliation()
        }
        accountChanges = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.closeCloudLinks() }
        routeChanges = NotificationCenter.default.publisher(for: .connectionRoutesChanged, object: self.setup.cloudPreferences)
            .sink { [weak self] _ in self?.applyRouteSettings() }
    }

    private func applyRouteSettings() {
        for (id, method) in scheduledStarts where !method.connectionRoute.isEnabled(in: setup.cloudPreferences) {
            startTasks[id]?.cancel()
        }
        setup.connectionRoutesDidChange()
        for link in links { link.model.connectionRoutesDidChange() }
        objectWillChange.send()
    }

    var targets: [Target] {
        let registered = Set(setup.registeredPeerFingerprints)
        let roster = ConnectionRoute.icloud.isEnabled(in: setup.cloudPreferences) ? setup.personalDevices : []
        let devices = Dictionary(roster.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var available = devices.values.filter { $0.kind == .mac }.map {
            let trusted = registered.contains($0.id)
            return Target(id: $0.id, name: link(for: $0.id)?.model.peerDisplayName ?? $0.name,
                          registered: trusted, canConnectUsingCloud: trusted)
        }
        available += registered.filter { devices[$0] == nil }.map { fingerprint in
            let previousName = link(for: fingerprint)?.model.peerDisplayName ?? setup.rememberedDisplayName(for: fingerprint)
            return Target(id: fingerprint, name: previousName ?? "Mac \(fingerprint.suffix(6))", registered: true,
                          canConnectUsingCloud: false)
        }
        return available.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }

    func link(for fingerprint: String) -> Link? {
        links.first { $0.id == fingerprint }
    }

    var availableLocalRoutes: [LocalDirectRoute] {
        (localDiscovery?.availableRoutes() ?? []).filter { $0.connectionRoute.isEnabled(in: setup.cloudPreferences) }
    }

    func startingLocalRoute(_ fingerprint: String) -> LocalDirectRoute? { scheduledStarts[fingerprint]?.localRoute }

    func isStartingConnection(to fingerprint: String) -> Bool { scheduledStarts[fingerprint] != nil }

    func canConnect(to fingerprint: String) -> Bool {
        guard setup.registeredPeerFingerprints.contains(fingerprint) else { return false }
        return preferredLocalRoute != nil || setup.canConnectUsingPersonalCloud(to: fingerprint) || setup.canConnectUsingPush(to: fingerprint)
    }

    private var preferredLocalRoute: LocalDirectRoute? {
        if let route = availableLocalRoutes.first { return route }
        // The monitor clears its cache before reading the new network. Do not
        // commit an automatic connection to CloudKit while that read is pending.
        if ConnectionRoute.lan.isEnabled(in: setup.cloudPreferences), localDiscovery?.shouldRecheckLAN() == true { return .sameNetwork }
        return nil
    }

    private func automaticMethod(for fingerprint: String) -> SessionModel.OutgoingSignalingMethod? {
        guard setup.registeredPeerFingerprints.contains(fingerprint) else { return nil }
        if let route = preferredLocalRoute { return .local(route) }
        GuestDiagnostics.record("direct.skipped reason=no-eligible-interface")
        return setup.preferredOutgoingSignaling(for: fingerprint)
    }

    func receivePushNotification(_ info: [AnyHashable: Any]) async -> Bool {
        guard ConnectionRoute.apns.isEnabled(in: setup.cloudPreferences) else { return false }
        switch info["kind"] as? String {
        case "enrollment-reply":
            return await setup.receiveBilateralRegistration(info)
        case "answer":
            guard let value = info["session"] as? String, let session = UUID(uuidString: value),
                  let signal = info["s"] as? String,
                  let link = links.first(where: { $0.model.acceptsPushAnswer(session: session) }),
                  isCurrent(link) else { return false }
            return await link.model.receivePushAnswer(signal, session: session)
        default:
            return false
        }
    }

    @discardableResult
    func resetPairings() async -> [String] {
        if let savedTool { forgetVisibleTool(for: savedTool.fingerprint) }
        let fingerprints: [String]
        do {
            fingerprints = try setup.registeredPeersForRemoval()
        } catch {
            // End live sessions even when the protected list cannot be enumerated for removal.
            #if os(macOS)
            for session in setup.incomingRegisteredSessions {
                if let peer = session.peerFingerprint { await setup.disconnectRegisteredDevice(peer) }
            }
            #endif
            if let peer = setup.peerFingerprint { await setup.disconnectRegisteredDevice(peer) }
            for link in links { await disconnect(link.id) }
            return [error.localizedDescription]
        }
        var failures: [String] = []
        for fingerprint in fingerprints {
            if let reason = await setup.unregisterDevice(fingerprint) {
                failures.append("\(fingerprint)\n\(reason)")
            }
            await disconnect(fingerprint)
        }
        return failures
    }

    func refresh() {
        setup.refreshPersonalDevices()
    }

    func clientWillResignActive() {
        guard !clientAway else { return }
        clientAway = true
        saveCurrentTab()
        cancelRestoreRetry()
        // UIKit can briefly report active between two app switches while WebKit
        // is still bringing back the terminal channel. Keep that tab's identity.
        let returning = resumeDeadline.map { ContinuousClock.now <= $0 } ?? false
        backgroundLinks = backgroundLinks.filter { id, previous in
            guard returning, let link = link(for: id), isCurrent(link), link.model.phase == .connected,
                  previous.terminalTabID != nil, let source = previous.terminalConnectionStart else { return false }
            return !link.model.terminalChannelReady && link.model.connectedAt == source
        }
        resumeDeadline = nil
        rememberConnectedLinks()
    }

    func clientDidEnterBackground() {
        saveCurrentTab()
        if clientAway {
            // A second Mac can finish connecting between the two UIKit notifications.
            rememberConnectedLinks()
        } else {
            clientWillResignActive()
        }
    }

    private func rememberConnectedLinks() {
        for link in links where backgroundLinks[link.id] == nil && isCurrent(link) {
            let model = link.model
            guard model.phase == .connected else { continue }
            backgroundLinks[link.id] = BackgroundLink(
                terminalTabID: model.selectedRemoteTerminalTabID,
                terminalConnectionStart: model.remoteTerminalAllowed ? model.connectedAt : nil,
                screenConnectionStart: model.remoteScreenAvailable && model.registeredScreen != nil ? model.connectedAt : nil,
                connectionID: model.offerID
            )
        }
    }

    func clientDidBecomeActive() {
        guard clientAway else { return }
        clientAway = false
        // WebKit can report a suspended connection's loss after UIKit becomes active,
        // including at the end of the transport's 30-second route recovery period.
        resumeDeadline = .now + .seconds(45)
        for link in links {
            reconnectInterruptedLink(link)
            repairClosedTerminal(link)
        }
        if let restoringTool, let link = link(for: restoringTool.fingerprint) {
            beginToolRecovery(restoringTool, on: link)
        }
    }

    func rememberVisibleTool(_ tool: ViewerResumeTarget.Tool, for fingerprint: String) {
        guard resumePreferences != nil, let link = link(for: fingerprint), isCurrent(link),
              link.model.phase == .connected, let source = link.model.connectedAt,
              tool == .terminal ? link.model.remoteTerminalAllowed : link.model.remoteScreenAvailable else { return }
        checkedColdStart = true
        let priorTab = savedTool.flatMap { $0.fingerprint == fingerprint && $0.tool == .terminal ? $0.terminalTabID : nil }
        let tab = tool == .terminal ? link.model.selectedRemoteTerminalTabID ?? priorTab : nil
        savedTool = ViewerResumeTarget(fingerprint: fingerprint, tool: tool, source: source, terminalTabID: tab,
                                      connectionID: link.model.offerID)
        cancelRestoreRetry()
        restoringTool = nil
    }

    private func saveCurrentTab() {
        guard let target = savedTool, target.tool == .terminal, let link = link(for: target.fingerprint),
              isCurrent(link), link.model.connectedAt == target.source, link.model.remoteTerminalAllowed,
              let tab = link.model.selectedRemoteTerminalTabID, tab != target.terminalTabID else { return }
        savedTool?.terminalTabID = tab
    }

    func forgetVisibleTool(for fingerprint: String) {
        guard let target = savedTool, target.fingerprint == fingerprint else { return }
        forgetVisibleTool()
    }

    func forgetVisibleTool() {
        cancelRestoreRetry()
        restoringTool = nil
        savedTool = nil
    }

    private func cancelRestoreRetry() {
        restoreRetry?.cancel()
        restoreRetry = nil
        if retryingVisibleToolFor != nil { retryingVisibleToolFor = nil }
    }

    /// Called by the first foreground scene, after its navigation stack exists.
    /// Push delivery can construct this object without opening any transport.
    func restoreVisibleTool() -> ViewerResumeTarget? {
        guard !clientAway, !checkedColdStart, let target = savedTool else { return nil }
        setup.reloadIdentityIfUnavailable()
        guard setup.identityError == nil else { return nil }
        checkedColdStart = true
        guard let link = selectLink(to: target.fingerprint) else {
            forgetVisibleTool(for: target.fingerprint)
            return nil
        }
        restoringTool = target
        beginToolRecovery(target, on: link)
        return target
    }

    private func beginToolRecovery(_ target: ViewerResumeTarget, on link: Link) {
        cancelRestoreRetry()
        guard isCurrent(link), !clientAway, link.model.phase != .connected else { return }
        retryingVisibleToolFor = link.id
        let recovery = BackgroundLink(terminalTabID: target.terminalTabID,
                                      terminalConnectionStart: target.tool == .terminal ? target.source : nil,
                                      screenConnectionStart: target.tool == .screen ? target.source : nil,
                                      connectionID: target.connectionID, visibleTarget: target)
        var started = scheduledStarts[link.id] != nil || link.model.cloudBusy || link.model.pushBusy ||
            (link.model.phase != .ended && link.model.phase != .idle)
        if !started { started = startToolRecovery(link, recovering: recovery) }
        // The directory and local interfaces may not be ready at launch. Older
        // hosts also retain the dead connection during their ICE recovery window.
        let deadline = ContinuousClock.now + .seconds(45)
        restoreRetry = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.retryingVisibleToolFor = nil
                    self?.restoreRetry = nil
                }
            }
            var retryAfter = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !self.clientAway, self.restoringTool == target, self.isCurrent(link),
                      link.model.phase != .connected else { return }
                if !started || (link.model.phase == .idle && self.scheduledStarts[link.id] == nil &&
                                !link.model.cloudBusy && !link.model.pushBusy) {
                    started = self.startToolRecovery(link, recovering: recovery)
                } else if self.scheduledStarts[link.id] == nil, link.model.phase == .ended {
                    guard link.model.connectionRejectionReason == .alreadyConnected else { return }
                    if ContinuousClock.now >= retryAfter {
                        started = self.startToolRecovery(link, recovering: recovery)
                        retryAfter = .now + .seconds(5)
                    }
                }
            }
            if !started { link.model.reportLocalSignalingFailure(URLError(.notConnectedToInternet)) }
        }
    }

    private func startToolRecovery(_ link: Link, recovering: BackgroundLink) -> Bool {
        guard let method = automaticMethod(for: link.id) else { return false }
        return startConnection(to: link.id, using: method, recovering: recovering) != nil
    }

    private func mayStart(_ link: Link, recovering: BackgroundLink?) -> Bool {
        guard !Task.isCancelled, isCurrent(link) else { return false }
        guard let target = recovering?.visibleTarget else { return true }
        return !clientAway && target == restoringTool
    }

    private func repairClosedTerminal(_ link: Link) {
        guard !clientAway, let resumeDeadline, .now <= resumeDeadline, isCurrent(link),
              let previous = backgroundLinks[link.id], !previous.attemptedTerminalRepair,
              let tab = previous.terminalTabID, let source = previous.terminalConnectionStart,
              link.model.phase == .connected, link.model.connectedAt == source, !link.model.terminalChannelReady else { return }
        Task { [weak self] in
            guard let self, !self.clientAway, self.isCurrent(link),
                  let current = self.backgroundLinks[link.id], !current.attemptedTerminalRepair,
                  current.terminalConnectionStart == source, current.terminalTabID == tab else { return }
            self.backgroundLinks[link.id]?.attemptedTerminalRepair = true
            await link.model.recoverTerminalChannel(tab: tab, source: source)
        }
    }

    private func reconnectInterruptedLink(_ link: Link) {
        guard !clientAway, let resumeDeadline, .now <= resumeDeadline,
              link.model.phase == .ended, link.model.transport.connectionWasInterrupted,
              let previous = backgroundLinks[link.id], isCurrent(link),
              let method = automaticMethod(for: link.id) else { return }
        GuestDiagnostics.record("viewer.app.reconnect")
        _ = startConnection(to: link.id, using: method, recovering: previous)
    }

    var canRegister: Bool {
        ConnectionRoute.icloud.isEnabled(in: setup.cloudPreferences) && (setup.phase == .idle || setup.phase == .ended) && !setup.cloudBusy &&
            !setup.personalDiscoveryBusy && setup.personalPairing == nil
    }

    func register(_ target: Target) async {
        guard canRegister, !setup.registeredPeerFingerprints.contains(target.id) else { return }
        if setup.phase == .ended { await setup.reset() }
        guard canRegister, setup.phase == .idle, !setup.registeredPeerFingerprints.contains(target.id),
              let device = setup.personalDevices.first(where: { $0.id == target.id && $0.kind == .mac }) else { return }
        setup.startPersonalPairing(with: device)
    }

    @discardableResult
    func connect(to fingerprint: String) -> Link? {
        if let existing = link(for: fingerprint), isCurrent(existing), existing.model.phase == .connected { return existing }
        if let target = restoringTool, target.fingerprint == fingerprint, let existing = link(for: fingerprint) {
            beginToolRecovery(target, on: existing)
            return existing
        }
        guard let method = automaticMethod(for: fingerprint) else { return nil }
        return startConnection(to: fingerprint, using: method)
    }

    @discardableResult
    func connectUsingCloud(to fingerprint: String) -> Link? {
        guard setup.canConnectUsingPersonalCloud(to: fingerprint) else { return nil }
        return startConnection(to: fingerprint, using: .cloud)
    }

    @discardableResult
    func connectUsingPush(to fingerprint: String) -> Link? {
        guard setup.canConnectUsingPush(to: fingerprint) else { return nil }
        return startConnection(to: fingerprint, using: .push)
    }

    private func startConnection(to fingerprint: String, using method: SessionModel.OutgoingSignalingMethod,
                                 recovering: BackgroundLink? = nil) -> Link? {
        guard method.connectionRoute.isEnabled(in: setup.cloudPreferences) else { return nil }
        guard let link = selectLink(to: fingerprint) else { return nil }
        guard scheduledStarts[fingerprint] == nil, !link.model.cloudBusy, !link.model.pushBusy,
              link.model.phase == .idle || link.model.phase == .ended else { return link }
        backgroundLinks.removeValue(forKey: fingerprint)
        if method == .cloud, link.model.phase == .idle {
            recovering?.prepare(link.model)
            startCloud(link)
            return link
        }
        scheduledStarts[fingerprint] = method
        let startedAt = ContinuousClock.now
        startTasks[fingerprint] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.link(for: fingerprint)?.model === link.model {
                    self.scheduledStarts.removeValue(forKey: fingerprint)
                    self.startTasks.removeValue(forKey: fingerprint)
                }
            }
            guard self.mayStart(link, recovering: recovering) else { return }
            if link.model.phase == .ended { await link.model.reset() }
            guard self.mayStart(link, recovering: recovering), link.model.phase == .idle else { return }
            var selected = method
            var fallbackFrom: LocalDirectRoute?
            if let route = method.localRoute {
                guard let fallback = await self.fallbackAfterLocalAttempts(link, first: route, recovering: recovering),
                      self.mayStart(link, recovering: recovering), link.model.phase == .idle else { return }
                selected = fallback.method
                fallbackFrom = fallback.attempted
                self.scheduledStarts[fingerprint] = selected
            }
            recovering?.prepare(link.model)
            switch selected {
            case .push:
                link.model.useSTUN = self.setup.useSTUN
                link.model.stunAddress = self.setup.stunAddress
                link.model.usePushRegistration(from: self.setup)
                // The host may still be waiting for the previous peer's 30-second ICE
                // recovery window. Repeat this Offer past that window while awaiting an Answer.
                let retries: [Duration] = recovering == nil ? [] : [.seconds(6), .seconds(12), .seconds(20)]
                await link.model.connectUsingPush(to: fingerprint, startedAt: method.localRoute != nil ? .now : startedAt,
                                                 retryIntervals: retries, fallbackFrom: fallbackFrom)
            case .cloud:
                self.startCloud(link, fallbackFrom: fallbackFrom)
            case .local:
                break
            }
        }
        return link
    }

    private func fallbackAfterLocalAttempts(_ link: Link, first: LocalDirectRoute, recovering: BackgroundLink?) async
        -> (method: SessionModel.OutgoingSignalingMethod, attempted: LocalDirectRoute?)? {
        guard let localDiscovery else { return nil }
        if first == .sameNetwork { await localDiscovery.refreshLAN() }
        var attempted: LocalDirectRoute?
        var discoveryError: Error?
        for route in [first] + availableLocalRoutes.filter({ $0 != first }) {
            guard mayStart(link, recovering: recovering) else { return nil }
            guard availableLocalRoutes.contains(route) else {
                discoveryError = URLError(.notConnectedToInternet)
                GuestDiagnostics.record("direct.skipped route=\(route.rawValue) reason=network-not-eligible")
                continue
            }
            if link.model.phase == .ended { await link.model.reset() }
            guard mayStart(link, recovering: recovering), link.model.phase == .idle else { return nil }
            recovering?.prepare(link.model)
            scheduledStarts[link.id] = .local(route)
            attempted = route
            GuestDiagnostics.record("direct.attempt route=\(route.rawValue)")
            do {
                if try await localDiscovery.connect(link, route) { return nil }
            } catch {
                discoveryError = error
                GuestDiagnostics.record("direct.attempt.failed route=\(route.rawValue) code=\((error as NSError).code)")
            }
        }
        guard mayStart(link, recovering: recovering),
              link.model.phase == .idle || link.model.phase == .ended else { return nil }
        guard let fallback = setup.preferredOutgoingSignaling(for: link.id) else {
            if let discoveryError { link.model.reportLocalSignalingFailure(discoveryError) }
            return nil
        }
        if link.model.phase == .ended { await link.model.reset() }
        if let attempted {
            GuestDiagnostics.record("direct.fallback from=\(attempted.rawValue) to=\(fallback == .push ? "apns" : "icloud")")
        }
        return (fallback, attempted)
    }

    func disconnect(_ fingerprint: String) async {
        forgetVisibleTool(for: fingerprint)
        guard let link = link(for: fingerprint), disconnecting.insert(fingerprint).inserted else { return }
        #if os(macOS)
        onWorkspaceTerminalEvent?(link, .ended)
        #endif
        startTasks.removeValue(forKey: fingerprint)?.cancel()
        backgroundLinks.removeValue(forKey: fingerprint)
        await link.model.reset()
        links.removeAll { $0.id == fingerprint }
        linkChanges.removeValue(forKey: fingerprint)
        scheduledStarts.removeValue(forKey: fingerprint)
        disconnecting.remove(fingerprint)
    }

    private func selectLink(to fingerprint: String) -> Link? {
        guard !disconnecting.contains(fingerprint),
              let target = targets.first(where: { $0.id == fingerprint && $0.registered }) else { return nil }
        if let existing = link(for: fingerprint) { return existing }
        guard let model = setup.makeOutgoingSession(for: fingerprint) else { return nil }
        let link = Link(id: target.id, fallbackName: target.name, model: model)
        #if os(macOS)
        if onLiveTerminalAlert != nil {
            model.onLiveTerminalAlert = { [weak self, weak model] notice in
                guard let self, let current = self.link(for: fingerprint), current.model === model,
                      self.isCurrent(current) else { return }
                self.onLiveTerminalAlert?(current, notice)
            }
        }
        #endif
        model.onViewerToolDenied = { [weak self, weak model] tool in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            #if os(macOS)
            if tool == .terminal { self.onWorkspaceTerminalEvent?(current, .ended) }
            #endif
            guard self.savedTool?.tool == tool else { return }
            self.forgetVisibleTool(for: fingerprint)
        }
        model.onConnectionInterrupted = { [weak self, weak model] in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            #if os(macOS)
            self.onWorkspaceTerminalEvent?(current, .interrupted)
            #endif
            self.reconnectInterruptedLink(current)
        }
        model.onTerminalChannelClosed = { [weak self, weak model] in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            #if os(macOS)
            self.onWorkspaceTerminalEvent?(current, .interrupted)
            #endif
            self.repairClosedTerminal(current)
        }
        var changes = Set<AnyCancellable>()
        model.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &changes)
        // @Published supplies the new phase before updating the old one. A deliberate
        // end while connected must also dismiss any pending terminal recovery.
        model.$phase.sink { [weak self, weak model] next in
            guard let self, let model, next == .ended, model.phase == .connected,
                  !model.transport.connectionWasInterrupted else { return }
            #if os(macOS)
            if let current = self.link(for: fingerprint), current.model === model {
                self.onWorkspaceTerminalEvent?(current, .ended)
            }
            #endif
            if self.resumePreferences != nil, !self.clientAway { self.forgetVisibleTool(for: fingerprint) }
        }.store(in: &changes)
        linkChanges[fingerprint] = changes
        links.append(link)
        return link
    }

    private func isCurrent(_ link: Link) -> Bool {
        guard !disconnecting.contains(link.id), let current = self.link(for: link.id) else { return false }
        return current.model === link.model && setup.registeredPeerFingerprints.contains(link.id)
    }

    private func startCloud(_ link: Link, fallbackFrom: LocalDirectRoute? = nil) {
        guard isCurrent(link), link.model.phase == .idle, !link.model.cloudBusy,
              setup.canConnectUsingPersonalCloud(to: link.id) else { return }
        link.model.useSTUN = setup.useSTUN
        link.model.stunAddress = setup.stunAddress
        link.model.connectUsingCloud(fallbackFrom: fallbackFrom)
    }

    private func scheduleLinkReconciliation() {
        guard !reconciling else { return }
        reconciling = true
        Task { [weak self] in
            guard let self else { return }
            self.reconciling = false
            let registered = Set(self.setup.registeredPeerFingerprints)
            if let target = self.savedTool, self.setup.identityError == nil, !registered.contains(target.fingerprint) {
                self.forgetVisibleTool(for: target.fingerprint)
            }
            let names = Dictionary(self.setup.personalDevices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            for index in self.links.indices {
                let link = self.links[index]
                if let name = names[link.id] ?? self.setup.rememberedDisplayName(for: link.id),
                   name != link.fallbackName { self.links[index].fallbackName = name }
            }
            for link in self.links where !registered.contains(link.id) {
                Task { [weak self] in
                    guard let self, !self.setup.registeredPeerFingerprints.contains(link.id) else { return }
                    await self.disconnect(link.id)
                }
            }
        }
    }

    private func isCloudLink(_ link: Link) -> Bool {
        if let starting = scheduledStarts[link.id] { return starting == .cloud }
        return !link.model.usesPushSignaling && !link.model.usesLocalSignaling
    }

    private func closeCloudLinks() {
        for link in links where isCloudLink(link) {
            backgroundLinks.removeValue(forKey: link.id)
            Task { [weak self] in
                guard let self, let current = self.link(for: link.id),
                      current.model === link.model, self.isCloudLink(current) else { return }
                await self.disconnect(link.id)
            }
        }
    }
}

extension OutgoingConnections {
    var visibleTargets: [Target] {
        let local = !availableLocalRoutes.isEmpty
        return targets.filter { target in
            if local && target.registered { return true }
            if !target.registered || target.canConnectUsingCloud || setup.canConnectUsingPush(to: target.id) { return true }
            guard let model = link(for: target.id)?.model else { return false }
            return model.cloudBusy || (model.phase != .idle && model.phase != .ended)
        }.sorted { first, second in
            @MainActor func priority(_ target: Target) -> Int {
                OutgoingDeviceState(model: link(for: target.id)?.model, registered: target.registered).rawValue
            }
            return priority(first) < priority(second)
        }
    }
}
