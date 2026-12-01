import CloudKit
import Combine
import Foundation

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
                     let rules = LANConnectionMonitor.shared.rules
                     return rules.isEnabled && !(rules.mode == .ssid ? rules.ssids : rules.gateways).isEmpty
                 }, refreshLAN: { await LANConnectionMonitor.shared.refresh() })
        }
    }

    let setup: SessionModel
    private let localDiscovery: LocalDiscovery?
    @Published private(set) var links: [Link] = []
    private var setupChanges: AnyCancellable?
    private var accountChanges: AnyCancellable?
    private var lanChanges: AnyCancellable?
    private var linkChanges: [String: AnyCancellable] = [:]
    private var verifiedHosts: [String: AnyCancellable] = [:]
    @Published private var scheduledStarts: [String: SessionModel.OutgoingSignalingMethod] = [:]
    private var startTasks: [String: Task<Void, Never>] = [:]
    private var disconnecting: Set<String> = []
    private var reconciling = false
    private struct BackgroundLink {
        let terminalTabID: UUID?
        let terminalConnectionStart: Date?
        let screenConnectionStart: Date?
        var attemptedTerminalRepair = false
    }
    private var backgroundLinks: [String: BackgroundLink] = [:]
    private var clientAway = false
    private var resumeDeadline: ContinuousClock.Instant?

    init(setup: SessionModel? = nil, localDiscovery: LocalDiscovery? = .current) {
        self.setup = setup ?? SessionModel()
        self.localDiscovery = localDiscovery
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
    }

    var targets: [Target] {
        let registered = Set(setup.registeredPeerFingerprints)
        let devices = Dictionary(setup.personalDevices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var available = devices.values.filter { $0.kind == .mac }.map {
            let trusted = registered.contains($0.id)
            return Target(id: $0.id, name: link(for: $0.id)?.model.peerDisplayName ?? $0.name,
                          registered: trusted, canConnectUsingCloud: trusted)
        }
        available += registered.filter { devices[$0] == nil }.map { fingerprint in
            let previousName = link(for: fingerprint)?.model.peerDisplayName ?? setup.rememberedDisplayName(for: fingerprint)
            return Target(id: fingerprint, name: previousName ?? "Mac \(fingerprint.suffix(6))", registered: true,
                          canConnectUsingCloud: setup.outgoingCloudRoute(for: fingerprint) != nil)
        }
        available += setup.sharedMacRegistrationTargets.keys.filter {
            !registered.contains($0) && devices[$0] == nil
        }.map { Target(id: $0, name: "Mac \($0.suffix(6))", registered: false, canConnectUsingCloud: false) }
        return available.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }

    func link(for fingerprint: String) -> Link? {
        links.first { $0.id == fingerprint }
    }

    var availableLocalRoutes: [LocalDirectRoute] {
        localDiscovery?.availableRoutes() ?? []
    }

    func startingLocalRoute(_ fingerprint: String) -> LocalDirectRoute? { scheduledStarts[fingerprint]?.localRoute }

    private func automaticMethod(for fingerprint: String) -> SessionModel.OutgoingSignalingMethod? {
        guard setup.registeredPeerFingerprints.contains(fingerprint) else { return nil }
        if let route = availableLocalRoutes.first { return .local(route) }
        // The monitor clears its cache before reading the new network. Do not
        // commit an automatic connection to CloudKit while that read is pending.
        if localDiscovery?.shouldRecheckLAN() == true { return .local(.sameNetwork) }
        GuestDiagnostics.record("direct.skipped reason=no-eligible-interface")
        return setup.preferredOutgoingSignaling(for: fingerprint)
    }

    func receivePushNotification(_ info: [AnyHashable: Any]) async -> Bool {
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

    func resetPairings() async {
        let fingerprints = setup.registeredPeerFingerprints
        for fingerprint in fingerprints {
            await setup.unregisterDevice(fingerprint)
            await disconnect(fingerprint)
        }
    }

    func refresh() {
        setup.refreshPersonalDevices()
    }

    func clientWillResignActive() {
        guard !clientAway else { return }
        clientAway = true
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
                screenConnectionStart: model.remoteScreenAvailable && model.registeredScreen != nil ? model.connectedAt : nil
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

    enum Registration { case personal, shared }

    var canRegister: Bool {
        (setup.phase == .idle || setup.phase == .ended) && !setup.cloudBusy && !setup.cloudSharingBusy &&
            !setup.personalDiscoveryBusy && setup.personalPairing == nil
    }

    func register(_ target: Target) async -> Registration? {
        guard canRegister, !setup.registeredPeerFingerprints.contains(target.id) else { return nil }
        if setup.phase == .ended { await setup.reset() }
        guard canRegister, setup.phase == .idle, !setup.registeredPeerFingerprints.contains(target.id) else { return nil }
        if let device = setup.personalDevices.first(where: { $0.id == target.id && $0.kind == .mac }) {
            setup.startPersonalPairing(with: device)
            return .personal
        }
        return setup.selectSharedRegistration(target.id) ? .shared : nil
    }

    @discardableResult
    func connect(to fingerprint: String) -> Link? {
        if let existing = link(for: fingerprint), isCurrent(existing), existing.model.phase == .connected { return existing }
        guard let method = automaticMethod(for: fingerprint) else { return nil }
        return startConnection(to: fingerprint, using: method)
    }

    @discardableResult
    func connectUsingCloud(to fingerprint: String) -> Link? {
        guard setup.outgoingCloudRoute(for: fingerprint) != nil else { return nil }
        return startConnection(to: fingerprint, using: .cloud)
    }

    @discardableResult
    func connectUsingPush(to fingerprint: String) -> Link? {
        guard setup.canConnectUsingPush(to: fingerprint) else { return nil }
        return startConnection(to: fingerprint, using: .push)
    }

    private func startConnection(to fingerprint: String, using method: SessionModel.OutgoingSignalingMethod,
                                 recovering: BackgroundLink? = nil) -> Link? {
        guard let link = selectLink(to: fingerprint) else { return nil }
        guard scheduledStarts[fingerprint] == nil, !link.model.cloudBusy, !link.model.pushBusy,
              link.model.phase == .idle || link.model.phase == .ended else { return link }
        backgroundLinks.removeValue(forKey: fingerprint)
        if method == .cloud, link.model.phase == .idle {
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
            guard self.isCurrent(link) else { return }
            if link.model.phase == .ended { await link.model.reset() }
            guard self.isCurrent(link), link.model.phase == .idle else { return }
            @MainActor func prepareRecovery() {
                link.model.preferredTerminalTabOnReconnect = recovering?.terminalTabID
                link.model.pendingTerminalReturn = recovering?.terminalConnectionStart.map { PeerToolReturnPermission(source: $0) }
                link.model.pendingScreenReturn = recovering?.screenConnectionStart.map { PeerToolReturnPermission(source: $0) }
            }
            prepareRecovery()
            var selected = method
            var fallbackFrom: LocalDirectRoute?
            if let route = method.localRoute {
                guard let fallback = await self.fallbackAfterLocalAttempts(link, first: route),
                      !Task.isCancelled, self.isCurrent(link), link.model.phase == .idle else { return }
                selected = fallback.method
                fallbackFrom = fallback.attempted
                self.scheduledStarts[fingerprint] = selected
                prepareRecovery()
            }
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

    private func fallbackAfterLocalAttempts(_ link: Link, first: LocalDirectRoute) async
        -> (method: SessionModel.OutgoingSignalingMethod, attempted: LocalDirectRoute?)? {
        guard let localDiscovery else { return nil }
        if first == .sameNetwork { await localDiscovery.refreshLAN() }
        var attempted: LocalDirectRoute?
        var discoveryError: Error?
        for route in [first] + availableLocalRoutes.filter({ $0 != first }) {
            guard !Task.isCancelled, isCurrent(link) else { return nil }
            guard availableLocalRoutes.contains(route) else {
                discoveryError = URLError(.notConnectedToInternet)
                GuestDiagnostics.record("direct.skipped route=\(route.rawValue) reason=network-not-eligible")
                continue
            }
            if link.model.phase == .ended { await link.model.reset() }
            guard !Task.isCancelled, isCurrent(link), link.model.phase == .idle else { return nil }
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
        guard !Task.isCancelled, isCurrent(link),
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
        guard let link = link(for: fingerprint), disconnecting.insert(fingerprint).inserted else { return }
        startTasks.removeValue(forKey: fingerprint)?.cancel()
        backgroundLinks.removeValue(forKey: fingerprint)
        await link.model.reset()
        links.removeAll { $0.id == fingerprint }
        linkChanges.removeValue(forKey: fingerprint)
        verifiedHosts.removeValue(forKey: fingerprint)
        scheduledStarts.removeValue(forKey: fingerprint)
        disconnecting.remove(fingerprint)
    }

    private func selectLink(to fingerprint: String) -> Link? {
        guard !disconnecting.contains(fingerprint),
              let target = targets.first(where: { $0.id == fingerprint && $0.registered }) else { return nil }
        if let existing = link(for: fingerprint) { return existing }
        guard let model = setup.makeOutgoingSession(for: fingerprint) else { return nil }
        let link = Link(id: target.id, fallbackName: target.name, model: model)
        model.onConnectionInterrupted = { [weak self, weak model] in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            self.reconnectInterruptedLink(current)
        }
        model.onTerminalChannelClosed = { [weak self, weak model] in
            guard let self, let current = self.link(for: fingerprint), current.model === model else { return }
            self.repairClosedTerminal(current)
        }
        linkChanges[fingerprint] = model.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        links.append(link)
        return link
    }

    private func isCurrent(_ link: Link) -> Bool {
        guard !disconnecting.contains(link.id), let current = self.link(for: link.id) else { return false }
        return current.model === link.model && setup.registeredPeerFingerprints.contains(link.id)
    }

    private func startCloud(_ link: Link, fallbackFrom: LocalDirectRoute? = nil) {
        guard isCurrent(link), link.model.phase == .idle, !link.model.cloudBusy,
              let route = setup.outgoingCloudRoute(for: link.id) else { return }
        link.model.useSTUN = setup.useSTUN
        link.model.stunAddress = setup.stunAddress
        if case .shared(let location) = route {
            verifiedHosts[link.id] = link.model.$phase
                .filter { $0 == .connected }.prefix(1)
                .sink { [weak self] _ in
                    guard let self, self.isCurrent(link) else { return }
                    self.setup.rememberOutgoingMac(link.id, at: location)
                }
        }
        link.model.connectOutgoingUsingCloud(via: route, fallbackFrom: fallbackFrom)
    }

    private func scheduleLinkReconciliation() {
        guard !reconciling else { return }
        reconciling = true
        Task { [weak self] in
            guard let self else { return }
            self.reconciling = false
            let registered = Set(self.setup.registeredPeerFingerprints)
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
