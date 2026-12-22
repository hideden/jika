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
    @Published private var scheduledStarts: [String: ConnectionProgress] = [:]
    // An old transport may still be finishing when its replacement is queued.
    // The scoped marker bridges that gap without keeping the old session alive.
    private struct QueuedRetry {
        let id = UUID()
        let progress: ConnectionProgress
    }
    @Published private var queuedRetries: [String: QueuedRetry] = [:]
    private var startTasks: [String: Task<Void, Never>] = [:]
    private var disconnecting: Set<String> = []
    private var reconciling = false
    private struct BackgroundLink {
        let terminalTabID: UUID?
        let terminalConnectionStart: Date?
        let screenConnectionStart: Date?
        let connectionID: UUID?
        // Only the two visible panes participate, never other windows on the link.
        var terminalDisplays: [UUID: UUID] = [:]
        var routeDeadline: ContinuousClock.Instant?
        var attemptedTerminalRepair = false
        var visibleTarget: ViewerResumeTarget?

        func matches(_ target: ViewerResumeTarget) -> Bool {
            guard let connectionID, target.connectionID == connectionID else { return false }
            switch target.tool {
            case .terminal: return target.source == terminalConnectionStart && target.terminalTabID == terminalTabID
            case .screen: return target.source == screenConnectionStart
            }
        }

        @MainActor func prepare(_ model: SessionModel) {
            model.preferredTerminalTabOnReconnect = terminalTabID
            model.pendingTerminalReturn = terminalConnectionStart.map { PeerToolReturnPermission(source: $0) }
            model.pendingScreenReturn = screenConnectionStart.map { PeerToolReturnPermission(source: $0) }
            model.replacingConnectionID = connectionID
        }
    }
    private var backgroundLinks: [String: BackgroundLink] = [:]
    private var clientAway = false
    private var enteredBackground = false
    private var resumeDeadline: ContinuousClock.Instant?
    private let terminalSuspensionDelay: Duration
    private var suspendDisplays: Task<Void, Never>?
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
         resumePreferences: UserDefaults? = nil, terminalSuspensionDelay: Duration = .seconds(12)) {
        self.setup = setup ?? SessionModel()
        self.localDiscovery = localDiscovery
        self.resumePreferences = resumePreferences
        self.terminalSuspensionDelay = terminalSuspensionDelay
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
        for (id, start) in scheduledStarts where !start.method.connectionRoute.isEnabled(in: setup.cloudPreferences) {
            startTasks[id]?.cancel()
        }
        setup.connectionRoutesDidChange()
        for link in links { link.model.connectionRoutesDidChange() }
        objectWillChange.send()
    }

    var targets: [Target] {
        let peers = setup.registeredPeerRoles
        let incomingOnly = Set(peers.compactMap { $0.direction == .incoming ? $0.fingerprint : nil })
        let registered = Set(peers.map(\.fingerprint)).subtracting(incomingOnly)
        let roster = ConnectionRoute.icloud.isEnabled(in: setup.cloudPreferences) ? setup.personalDevices : []
        let devices = Dictionary(roster.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var available = devices.values.filter { $0.kind == .mac && !incomingOnly.contains($0.id) }.map {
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

    func startingLocalRoute(_ fingerprint: String) -> LocalDirectRoute? { scheduledStarts[fingerprint]?.method.localRoute }

    func isStartingConnection(to fingerprint: String) -> Bool {
        scheduledStarts[fingerprint] != nil || queuedRetries[fingerprint] != nil
    }

    func displayedProgress(for link: Link) -> ConnectionProgress? {
        queuedRetries[link.id]?.progress ?? link.model.connectionProgress ?? scheduledStarts[link.id]
    }

    private func initialProgress(_ method: SessionModel.OutgoingSignalingMethod,
                                 turn: TURNFallback? = nil) -> ConnectionProgress {
        ConnectionProgress(method: method, usesSTUN: setup.useSTUN,
                           stage: method.localRoute == nil ? .preparing : .discovering,
                           turn: turn)
    }

    /// An empty monitor cache is not evidence that a registered Mac is offline.
    /// Permission to browse is checked separately, after refreshing the interface list.
    var canCheckLAN: Bool { localDiscovery != nil && setup.isConnectionRouteEnabled(.lan) }

    func canConnect(to fingerprint: String) -> Bool {
        guard setup.canInitiateConnection(to: fingerprint) else { return false }
        return canCheckLAN || preferredLocalRoute != nil || setup.canConnectUsingServer(to: fingerprint) ||
            setup.canConnectUsingPersonalCloud(to: fingerprint) || setup.canConnectUsingPush(to: fingerprint)
    }

    private var preferredLocalRoute: LocalDirectRoute? {
        if let route = availableLocalRoutes.first { return route }
        // The monitor clears its cache before reading the new network. Do not
        // commit an automatic connection to CloudKit while that read is pending.
        if ConnectionRoute.lan.isEnabled(in: setup.cloudPreferences), localDiscovery?.shouldRecheckLAN() == true { return .sameNetwork }
        return nil
    }

    private func automaticMethod(for fingerprint: String) -> SessionModel.OutgoingSignalingMethod? {
        guard setup.canInitiateConnection(to: fingerprint) else { return nil }
        if let route = preferredLocalRoute {
            if let hint = setup.recentRoute(for: fingerprint) {
                if let previous = availableLocalRoutes.first(where: { $0.connectionRoute == hint.route }) {
                    return .local(previous)
                }
                // Only skip a lookup that actually failed on this network. A new
                // local interface or changed privacy setting must be honored.
                if hint.failedLocal == route, availableLocalRoutes == [route],
                   let preferred = setup.preferredOutgoingSignaling(for: fingerprint, usableOnly: true),
                   preferred.connectionRoute == hint.route {
                    GuestDiagnostics.record("direct.skipped reason=recent-failure")
                    return preferred
                }
            }
            return .local(route)
        }
        if let method = setup.preferredOutgoingSignaling(for: fingerprint, usableOnly: canCheckLAN) {
            GuestDiagnostics.record("direct.skipped reason=no-eligible-interface")
            return method
        }
        return canCheckLAN ? .local(.sameNetwork) : nil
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
                  let source = previous.terminalConnectionStart else { return false }
            guard link.model.connectedAt == source, link.model.offerID == previous.connectionID else { return false }
            if !link.model.terminalChannelReady { return true }
            return panes(link.model).contains { pane in
                guard let tab = pane.tabID, let timeout = pane.displayTimeoutID else { return false }
                return previous.terminalDisplays[tab] == timeout
            }
        }
        resumeDeadline = nil
        rememberConnectedLinks()
    }

    func clientDidEnterBackground() {
        enteredBackground = true
        saveCurrentTab()
        if clientAway {
            // A second Mac can finish connecting between the two UIKit notifications.
            rememberConnectedLinks()
        } else {
            clientWillResignActive()
        }
        // A short app switch or Control Center should keep the live renderer.
        // This is best effort within the existing UIKit handoff, with no new assertion.
        guard suspendDisplays == nil, let target = savedTool, target.tool == .terminal,
              let previous = backgroundLinks[target.fingerprint], previous.matches(target),
              !previous.terminalDisplays.isEmpty else { return }
        suspendDisplays = Task { [weak self, terminalSuspensionDelay] in
            do { try await Task.sleep(for: terminalSuspensionDelay) } catch { return }
            guard let self, self.clientAway, self.savedTool == target,
                  let link = self.link(for: target.fingerprint) else { return }
            self.updateTerminalDisplays(link, suspending: true)
        }
    }

    private func panes(_ model: SessionModel) -> [RemoteTerminalAttachment] {
        [model.primaryTerminal, model.secondaryTerminal].compactMap { $0 }
    }

    private func rememberConnectedLinks() {
        for link in links where backgroundLinks[link.id] == nil && isCurrent(link) {
            let model = link.model
            guard model.phase == .connected else { continue }
            var previous = BackgroundLink(
                terminalTabID: model.selectedRemoteTerminalTabID,
                terminalConnectionStart: model.remoteTerminalAllowed ? model.connectedAt : nil,
                screenConnectionStart: model.remoteScreenAvailable && model.registeredScreen != nil ? model.connectedAt : nil,
                connectionID: model.offerID
            )
            if model.remoteTerminalAllowed {
                for pane in panes(model) {
                    if let tab = pane.tabID, let display = pane.id { previous.terminalDisplays[tab] = display }
                }
            }
            backgroundLinks[link.id] = previous
        }
    }

    func clientDidBecomeActive() {
        guard clientAway else { return }
        clientAway = false
        defer { enteredBackground = false }
        suspendDisplays?.cancel()
        suspendDisplays = nil
        // WebKit can report a suspended connection's loss after UIKit becomes active,
        // including at the end of the transport's 30-second route recovery period.
        resumeDeadline = .now + .seconds(45)
        for link in links {
            if enteredBackground, link.model.phase == .connected, backgroundLinks[link.id] != nil {
                Task { [weak self] in
                    guard let self, self.isReturning(link), self.isCurrent(link),
                          link.model.offerID == self.backgroundLinks[link.id]?.connectionID else { return }
                    await link.model.transport.refreshRegisteredRoute()
                }
            }
            updateTerminalDisplays(link)
            reconnectInterruptedLink(link)
            repairClosedTerminal(link)
        }
        if restoreRetry == nil, let restoringTool, let link = link(for: restoringTool.fingerprint) {
            beginToolRecovery(restoringTool, on: link)
        }
    }

    func rememberVisibleTool(_ tool: ViewerResumeTarget.Tool, for fingerprint: String) {
        guard resumePreferences != nil, let link = link(for: fingerprint), isCurrent(link),
              link.model.phase == .connected, let source = link.model.connectedAt,
              tool == .terminal ? link.model.remoteTerminalAllowed : link.model.remoteScreenAvailable else { return }
        checkedColdStart = true
        if let previous = savedTool, previous.tool == .terminal,
           previous.fingerprint != fingerprint || tool != .terminal {
            discardSuspendedDisplays()
        }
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
        guard savedTool?.fingerprint == fingerprint || restoringTool?.fingerprint == fingerprint else { return }
        forgetVisibleTool()
    }

    func forgetVisibleTool() {
        discardSuspendedDisplays()
        cancelRestoreRetry()
        restoringTool = nil
        savedTool = nil
    }

    private func discardSuspendedDisplays() {
        suspendDisplays?.cancel()
        suspendDisplays = nil
        if let target = savedTool, let link = link(for: target.fingerprint) {
            for pane in panes(link.model) where pane.outputSuspended {
                pane.detach()
                pane.state = .closed(L("control.remote.ended"))
            }
        }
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

    private func beginToolRecovery(_ target: ViewerResumeTarget, on link: Link, previous: BackgroundLink? = nil) {
        cancelRestoreRetry()
        guard isCurrent(link), !clientAway, link.model.phase != .connected else { return }
        retryingVisibleToolFor = link.id
        var recovery = previous ?? BackgroundLink(terminalTabID: target.terminalTabID,
                                                  terminalConnectionStart: target.tool == .terminal ? target.source : nil,
                                                  screenConnectionStart: target.tool == .screen ? target.source : nil,
                                                  connectionID: target.connectionID)
        recovery.visibleTarget = target
        var started = isStartingConnection(to: link.id) || link.model.cloudBusy || link.model.pushBusy ||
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
                if !started || (link.model.phase == .idle && !self.isStartingConnection(to: link.id) &&
                                !link.model.cloudBusy && !link.model.pushBusy) {
                    started = self.startToolRecovery(link, recovering: recovery)
                } else if !self.isStartingConnection(to: link.id), link.model.phase == .ended {
                    guard link.model.connectionRejectionReason == .alreadyConnected else { return }
                    if ContinuousClock.now >= retryAfter {
                        started = self.startToolRecovery(link, recovering: recovery)
                        retryAfter = .now + .seconds(5)
                    }
                }
            }
            if !started || (link.model.phase == .idle && self?.isStartingConnection(to: link.id) == false) {
                link.model.reportLocalSignalingFailure(URLError(.notConnectedToInternet))
            }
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

    private func isReturning(_ link: Link) -> Bool {
        guard !clientAway, let resumeDeadline, let previous = backgroundLinks[link.id] else { return false }
        return .now <= max(resumeDeadline, previous.routeDeadline ?? resumeDeadline)
    }

    private func routeRecoveryChanged(_ recovering: Bool, on link: Link) {
        guard isCurrent(link), isReturning(link), link.model.offerID == backgroundLinks[link.id]?.connectionID else { return }
        GuestDiagnostics.record(recovering ? "viewer.route.paused" : "viewer.route.restored")
        if recovering {
            // A route loss detected near the end of the foreground window gets
            // one complete ICE recovery and final probe, never a rolling extension.
            if backgroundLinks[link.id]?.routeDeadline == nil {
                backgroundLinks[link.id]?.routeDeadline = .now + .seconds(35)
            }
        } else {
            updateTerminalDisplays(link)
            repairClosedTerminal(link)
        }
    }

    private func updateTerminalDisplays(_ link: Link, suspending: Bool = false) {
        guard suspending ? clientAway : isReturning(link),
              isCurrent(link), let previous = backgroundLinks[link.id], !previous.attemptedTerminalRepair,
              let target = savedTool, target.tool == .terminal, target.fingerprint == link.id,
              previous.matches(target) else { return }
        let model = link.model
        guard model.canOpenRemoteTerminal, !model.isGuestTerminal, model.terminalChannelReady, !model.transport.isRecoveringRoute,
              model.remoteTerminalAllowed, model.offerID == previous.connectionID,
              model.connectedAt == target.source,
              (model.selectedRemoteTerminalTabID ?? model.preferredTerminalTabOnReconnect) == target.terminalTabID else { return }
        for pane in panes(model) {
            guard let tab = pane.tabID, let display = previous.terminalDisplays[tab],
                  model.remoteTerminalTabs.contains(where: { $0.id == tab }) else { continue }
            if suspending {
                if pane.id == display { pane.suspendOutput() }
            } else if pane.id == display, pane.outputSuspended {
                // Keep the old ID for an in-flight timeout until the Mac confirms
                // the new one. resumeOutput rotates the ID synchronously.
                pane.resumeOutput()
            } else if pane.displayTimeoutID == display, case .closed = pane.state {
                // Older Macs, or an expired background assertion, can leave just
                // the display closed on an otherwise healthy terminal channel.
                backgroundLinks[link.id]?.terminalDisplays[tab] = nil
                GuestDiagnostics.record("viewer.terminal.reopen")
                pane.open(tab)
            }
        }
    }

    private func repairClosedTerminal(_ link: Link) {
        guard isReturning(link), isCurrent(link), !link.model.transport.isRecoveringRoute,
              let previous = backgroundLinks[link.id], !previous.attemptedTerminalRepair,
              let source = previous.terminalConnectionStart,
              link.model.phase == .connected, link.model.connectedAt == source, !link.model.terminalChannelReady else { return }
        Task { [weak self] in
            guard let self, self.isReturning(link), self.isCurrent(link),
                  !link.model.terminalChannelReady, !link.model.transport.isRecoveringRoute,
                  let current = self.backgroundLinks[link.id], !current.attemptedTerminalRepair,
                  current.terminalConnectionStart == source, current.terminalTabID == previous.terminalTabID,
                  current.connectionID == link.model.offerID else { return }
            // A lost channel also removes the launch button. Restore its permission
            // handshake even on the dashboard, without opening a hidden tab.
            let visible = self.savedTool.map {
                $0.tool == .terminal && $0.fingerprint == link.id && current.matches($0)
            } ?? false
            let tab = self.resumePreferences == nil || visible ? current.terminalTabID : nil
            self.backgroundLinks[link.id]?.attemptedTerminalRepair = true
            GuestDiagnostics.record("viewer.terminal.channel-repair")
            await link.model.recoverTerminalChannel(tab: tab, source: source)
        }
    }

    private func reconnectInterruptedLink(_ link: Link) {
        guard isReturning(link),
              link.model.phase == .ended, link.model.transport.connectionWasInterrupted,
              let previous = backgroundLinks[link.id], isCurrent(link) else { return }
        GuestDiagnostics.record("viewer.app.reconnect")
        if let target = savedTool, target.fingerprint == link.id, previous.matches(target) {
            // Use the same cancellable wait as launch. Both the initial lookup
            // and a LAN refresh can precede the return of the directory.
            guard restoringTool == nil else { return }
            restoringTool = target
            beginToolRecovery(target, on: link, previous: previous)
            return
        }
        guard let method = automaticMethod(for: link.id) else { return }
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
    func connectUsingServer(to fingerprint: String) -> Link? {
        guard setup.canConnectUsingServer(to: fingerprint) else { return nil }
        return startConnection(to: fingerprint, using: .signaling)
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

    private func prepareExchange(_ link: Link, using method: SessionModel.OutgoingSignalingMethod,
                                 recovering: BackgroundLink?, fullRetry: Bool, replacing: UUID?, turn: TURNFallback? = nil) {
        let model = link.model
        recovering?.prepare(model)
        model.forceFullExchange = fullRetry
        model.turnFallback = turn
        model.recentRouteHint = nil
        model.retryConnection = nil
        if fullRetry {
            model.replacingConnectionID = replacing
            if case .connect = turn { return }
        } else if let hint = setup.recentRoute(for: link.id), hint.route == method.connectionRoute {
            model.recentRouteHint = hint
        }
        let peer = link.id
        // Each retry is bound to the registration and exchange used by its
        // predecessor. Never hand credentials to a replacement registration.
        let registration = setup.mcpRegistration(for: peer)
        let endpoint = method == .signaling ? setup.signalEndpoint(for: peer) : nil
        model.retryConnection = { [weak self, weak model] failedID, next in
            guard let self, let model else { return }
            let pending = self.startTasks[peer]
            let retry = QueuedRetry(progress: self.initialProgress(method, turn: next))
            self.queuedRetries[peer] = retry
            Task { @MainActor [weak self, weak model] in
                await pending?.value
                guard let self, self.queuedRetries[peer]?.id == retry.id else { return }
                defer { self.queuedRetries[peer] = nil }
                guard let model, let current = self.link(for: peer), current.model === model,
                      self.isCurrent(current), model.phase == .ended, !self.clientAway,
                      let registration, self.setup.mcpRegistration(for: peer) == registration,
                      self.mayStart(current, recovering: recovering),
                      method.connectionRoute.isEnabled(in: self.setup.cloudPreferences),
                      method != .signaling || self.setup.signalEndpoint(for: peer) == endpoint else { return }
                _ = self.startConnection(to: peer, using: method, recovering: recovering,
                                         fullRetry: true, replacing: failedID, turn: next)
            }
        }
    }

    private func startConnection(to fingerprint: String, using method: SessionModel.OutgoingSignalingMethod,
                                 recovering: BackgroundLink? = nil, fullRetry: Bool = false, replacing: UUID? = nil,
                                 turn: TURNFallback? = nil) -> Link? {
        guard method.connectionRoute.isEnabled(in: setup.cloudPreferences) else { return nil }
        guard let link = selectLink(to: fingerprint) else { return nil }
        guard scheduledStarts[fingerprint] == nil, queuedRetries[fingerprint] == nil || fullRetry,
              !link.model.cloudBusy, !link.model.pushBusy,
              link.model.phase == .idle || link.model.phase == .ended else { return link }
        backgroundLinks.removeValue(forKey: fingerprint)
        if method == .cloud, link.model.phase == .idle {
            prepareExchange(link, using: method, recovering: recovering, fullRetry: fullRetry, replacing: replacing, turn: turn)
            startCloud(link)
            return link
        }
        scheduledStarts[fingerprint] = initialProgress(method, turn: turn)
        let startedAt = ContinuousClock.now
        startTasks[fingerprint] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.link(for: fingerprint)?.model === link.model {
                    self.scheduledStarts.removeValue(forKey: fingerprint)
                    self.startTasks.removeValue(forKey: fingerprint)
                    // A verified data channel can be interrupted while the last
                    // ICE batch is still on its way. A foreground request made
                    // in that window was waiting for this start task to finish.
                    if !Task.isCancelled && link.model.usesServerSignaling {
                        self.reconnectInterruptedLink(link)
                    }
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
                self.scheduledStarts[fingerprint] = self.initialProgress(selected)
            }
            self.prepareExchange(link, using: selected, recovering: recovering, fullRetry: fullRetry,
                                 replacing: replacing, turn: turn)
            let startedOnServer = selected == .signaling
            if startedOnServer {
                let destination: SignalingDestination
                do { destination = try self.setup.signalDestination(for: fingerprint) }
                catch { link.model.reportLocalSignalingFailure(error); return }
                link.model.useSTUN = self.setup.useSTUN
                link.model.stunAddress = self.setup.stunAddress
                // Recheck the registration and settings at the point of use. An
                // endpoint change, cancellation or a new pairing retires this attempt.
                @MainActor func alternative() -> SessionModel.OutgoingSignalingMethod? {
                    guard !fullRetry, !self.clientAway, self.mayStart(link, recovering: recovering),
                          (try? self.setup.signalDestination(for: fingerprint)) == destination else { return nil }
                    return self.setup.preferredAppleRoute(for: fingerprint)
                }
                guard let failure = await link.model.connectUsingServer(destination, fallbackFrom: fallbackFrom,
                    canFallBack: { alternative() != nil }) else { return }
                let previous = link.model.replacingConnectionID ?? link.model.offerID
                await link.model.reset()
                guard self.mayStart(link, recovering: recovering), link.model.phase == .idle else { return }
                guard let next = alternative() else {
                    link.model.reportLocalSignalingFailure(failure)
                    return
                }
                selected = next
                self.scheduledStarts[fingerprint] = self.initialProgress(next)
                self.prepareExchange(link, using: next, recovering: recovering, fullRetry: false, replacing: nil)
                link.model.replacingConnectionID = previous
                GuestDiagnostics.record("connection.signal.no-receipt fallback=\(next == .push ? "apns" : "icloud")")
            }
            switch selected {
            case .push:
                link.model.useSTUN = self.setup.useSTUN
                link.model.stunAddress = self.setup.stunAddress
                link.model.usePushRegistration(from: self.setup)
                // The host may still be waiting for the previous peer's 30-second ICE
                // recovery window. Repeat this Offer past that window while awaiting an Answer.
                let retries: [Duration] = recovering == nil ? [] : [.seconds(6), .seconds(12), .seconds(20)]
                await link.model.connectUsingPush(to: fingerprint, startedAt: method == .push ? startedAt : .now,
                                                 retryIntervals: retries, fallbackFrom: fallbackFrom,
                                                 afterMissingServerReceipt: startedOnServer)
            case .cloud:
                self.startCloud(link, fallbackFrom: fallbackFrom, afterMissingServerReceipt: startedOnServer)
            case .local, .signaling:
                break
            }
        }
        return link
    }

    private struct LANUnavailable: LocalizedError {
        let hasRules: Bool
        var errorDescription: String? {
            hasRules ? L("connection.lan.not.allowed") : L("connection.lan.needs.network")
        }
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
                if route == .sameNetwork {
                    discoveryError = LANUnavailable(hasRules: LANConnectionRules.load(from: setup.cloudPreferences).hasActiveRules)
                } else {
                    discoveryError = URLError(.notConnectedToInternet)
                }
                GuestDiagnostics.record("direct.skipped route=\(route.rawValue) reason=network-not-eligible")
                continue
            }
            if link.model.phase == .ended { await link.model.reset() }
            guard mayStart(link, recovering: recovering), link.model.phase == .idle else { return nil }
            recovering?.prepare(link.model)
            scheduledStarts[link.id] = initialProgress(.local(route))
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
        guard let fallback = setup.preferredOutgoingSignaling(for: link.id, usableOnly: true) else {
            if attempted == nil, recovering?.visibleTarget != nil { return nil }
            if let discoveryError { link.model.reportLocalSignalingFailure(discoveryError) }
            return nil
        }
        if link.model.phase == .ended { await link.model.reset() }
        if let attempted {
            let next = fallback == .signaling ? "signaling" : (fallback == .push ? "apns" : "icloud")
            GuestDiagnostics.record("direct.fallback from=\(attempted.rawValue) to=\(next)")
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
        queuedRetries.removeValue(forKey: fingerprint)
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
        model.transport.onRegisteredRouteRecovery = { [weak self, weak model] recovering in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            self.routeRecoveryChanged(recovering, on: current)
        }
        model.onTerminalChannelClosed = { [weak self, weak model] in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            #if os(macOS)
            self.onWorkspaceTerminalEvent?(current, .interrupted)
            #endif
            self.repairClosedTerminal(current)
        }
        model.onTerminalDisplayTimeout = { [weak self, weak model] in
            // A queued end can arrive after activation. Let a change of tab or
            // revocation in this turn take precedence over reopening the pane.
            Task { @MainActor [weak self, weak model] in
                guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
                self.updateTerminalDisplays(current)
            }
        }
        model.preserveTerminalSelection = { [weak self, weak model] tab in
            guard let self, let current = self.link(for: fingerprint), current.model === model,
                  self.clientAway || self.isReturning(current),
                  let target = self.savedTool, target.tool == .terminal, target.fingerprint == fingerprint,
                  target.terminalTabID == tab, target.connectionID == model?.offerID else { return false }
            return self.backgroundLinks[fingerprint]?.matches(target) == true
        }
        var changes = Set<AnyCancellable>()
        model.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &changes)
        model.$connectionRejectionReason.sink { [weak self, weak model] reason in
            guard reason == .endedByHost, let self, self.link(for: fingerprint)?.model === model else { return }
            GuestDiagnostics.record("viewer.app.ended-by-host")
            self.backgroundLinks.removeValue(forKey: fingerprint)
            self.forgetVisibleTool(for: fingerprint)
        }.store(in: &changes)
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
            self.backgroundLinks.removeValue(forKey: fingerprint)
            self.forgetVisibleTool(for: fingerprint)
        }.store(in: &changes)
        linkChanges[fingerprint] = changes
        links.append(link)
        return link
    }

    private func isCurrent(_ link: Link) -> Bool {
        guard !disconnecting.contains(link.id), let current = self.link(for: link.id) else { return false }
        return current.model === link.model && setup.registeredPeerFingerprints.contains(link.id)
    }

    private func startCloud(_ link: Link, fallbackFrom: LocalDirectRoute? = nil,
                            afterMissingServerReceipt: Bool = false) {
        guard isCurrent(link), link.model.phase == .idle, !link.model.cloudBusy,
              setup.canConnectUsingPersonalCloud(to: link.id) else { return }
        link.model.useSTUN = setup.useSTUN
        link.model.stunAddress = setup.stunAddress
        link.model.connectUsingCloud(fallbackFrom: fallbackFrom, afterMissingServerReceipt: afterMissingServerReceipt)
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
        if let starting = scheduledStarts[link.id] { return starting.method == .cloud }
        return !link.model.usesPushSignaling && !link.model.usesLocalSignaling && !link.model.usesServerSignaling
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
        let local = canCheckLAN || !availableLocalRoutes.isEmpty
        return targets.filter { target in
            if local && target.registered { return true }
            if !target.registered || target.canConnectUsingCloud || setup.canConnectUsingPush(to: target.id) ||
                setup.canConnectUsingServer(to: target.id) { return true }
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
