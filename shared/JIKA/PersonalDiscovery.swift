import CryptoKit
import Foundation

struct PersonalPairingPrompt: Equatable {
    let peerName: String
    let comparisonCode: String?
    let approved: Bool
    let isIncoming: Bool
}

@MainActor
final class PersonalDiscoveryState {
    let factory: @MainActor () -> any PersonalDeviceDirectoryStore
    let pollInterval: Duration?
    var store: (any PersonalDeviceDirectoryStore)?
    var deviceName: String?
    var isActive = false
    var lastRosterRead = Date.distantPast
    var published = false
    var poll: Task<Void, Never>?
    private var shareRetirement: Task<Void, Never>?
    private var nextRetirementAttempt = Date.distantPast
    var action: Task<Void, Never>?
    var actionPeer: String?
    var exchange: PersonalDeviceExchange?
    var approvedID: UUID?
    var dismissedExchangeID: UUID?

    init(factory: @escaping @MainActor () -> any PersonalDeviceDirectoryStore, pollInterval: Duration?) {
        self.factory = factory
        self.pollInterval = pollInterval
    }

    func retireSharesIfNeeded() {
        guard let store, shareRetirement == nil, Date.now >= nextRetirementAttempt else { return }
        shareRetirement = Task { [weak self] in
            let finished: Bool
            do {
                finished = try await store.retireLegacyShares()
            } catch {
                guard !Task.isCancelled else { return }
                GuestDiagnostics.record("icloud.share.retirement.unavailable")
                finished = false
            }
            guard let self, !Task.isCancelled else { return }
            // A full scan covers this account's invitations from all its devices.
            nextRetirementAttempt = finished ? .distantFuture : Date.now.addingTimeInterval(60)
            shareRetirement = nil
        }
    }

    func cancelRetirement(accountChanged: Bool) {
        shareRetirement?.cancel()
        shareRetirement = nil
        if accountChanged { nextRetirementAttempt = .distantPast }
    }

    deinit {
        poll?.cancel()
        shareRetirement?.cancel()
        action?.cancel()
    }
}

extension SessionModel {
    func startPersonalDiscovery(deviceName: String) {
        let state = personalDiscovery
        if state.deviceName != deviceName { state.published = false }
        state.deviceName = deviceName
        state.isActive = true
        guard isConnectionRouteEnabled(.icloud) else { return }
        if state.store == nil { state.store = state.factory() }
        refreshPersonalDevices()
    }

    func updatePersonalDiscoveryRoute() {
        let state = personalDiscovery
        if isConnectionRouteEnabled(.icloud) {
            if state.isActive, state.store == nil, let name = state.deviceName { startPersonalDiscovery(deviceName: name) }
            return
        }
        state.poll?.cancel()
        state.poll = nil
        state.cancelRetirement(accountChanged: false)
        state.action?.cancel()
        state.action = nil
        state.actionPeer = nil
        if let exchange = state.exchange { state.dismissedExchangeID = exchange.id }
        clearPersonalPrompt()
        state.store = nil
        state.published = false
        state.lastRosterRead = .distantPast
        personalDevices = []
        personalDiscoveryBusy = false
        personalDeviceStatus = nil
    }

    func stopPersonalDiscovery() {
        personalDiscovery.cancelRetirement(accountChanged: false)
        personalDiscovery.isActive = false
        personalDiscovery.poll?.cancel()
        personalDiscovery.poll = nil
    }

    func personalAccountDidChange() {
        let state = personalDiscovery
        state.cancelRetirement(accountChanged: true)
        state.poll?.cancel()
        state.action?.cancel()
        state.action = nil
        state.actionPeer = nil
        state.dismissedExchangeID = nil
        state.store = nil
        state.published = false
        clearPersonalPrompt()
        personalDevices = []
        personalDeviceStatus = nil
        personalDiscoveryBusy = false
        if state.isActive, let name = state.deviceName { startPersonalDiscovery(deviceName: name) }
    }

    func refreshPersonalDevices() {
        personalDiscovery.lastRosterRead = .distantPast
        schedulePersonalPoll()
    }

    func republishPersonalRegistration() {
        personalDiscovery.published = false
        refreshPersonalDevices()
    }

    func invalidatePersonalPairing(with fingerprint: String) {
        let state = personalDiscovery
        let exchange = state.exchange
        guard state.actionPeer == fingerprint || exchange?.source == fingerprint || exchange?.target == fingerprint else { return }
        state.action?.cancel()
        state.action = nil
        state.actionPeer = nil
        personalDiscoveryBusy = false
        clearPersonalPrompt()
        if isConnectionRouteEnabled(.icloud), let exchange, let store = state.store {
            state.dismissedExchangeID = exchange.id
            Task { try? await store.cancel(exchange, by: ownFingerprint) }
        }
        schedulePersonalPoll()
    }

    private func schedulePersonalPoll() {
        let state = personalDiscovery
        state.poll?.cancel()
        guard isConnectionRouteEnabled(.icloud), state.isActive, state.action == nil, state.store != nil else { return }
        state.poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.pollPersonalDevices() else { return }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private func pollPersonalDevices() async -> Duration {
        let state = personalDiscovery
        guard isConnectionRouteEnabled(.icloud) else { return state.pollInterval ?? .seconds(15) }
        state.retireSharesIfNeeded()
        guard let store = state.store, let name = state.deviceName, !ownFingerprint.isEmpty else {
            return state.pollInterval ?? .seconds(15)
        }
        do {
            if !state.published || Date().timeIntervalSince(state.lastRosterRead) > 30 || state.pollInterval != nil {
                let roster: [PersonalDevice]
                if state.published {
                    roster = try await store.devices()
                } else {
                    let withdrawals = try personalPairingRevocations
                    let device = PersonalDevice(id: ownFingerprint, name: name, kind: role == .mac ? .mac : .phone,
                                                revokedPairings: withdrawals.isEmpty ? nil : withdrawals,
                                                supportedProtocolVersions: JIKAProtocolVersion.supported)
                    roster = try await store.register(device)
                }
                try Task.checkCancellation()
                state.published = true
                state.lastRosterRead = Date()
                await updatePersonalDevices(roster)
                try Task.checkCancellation()
                if state.exchange == nil { personalDeviceStatus = nil }
            }
            if canExchangePersonalKeys && (state.exchange != nil || role == .mac) {
                try await pollPersonalExchange(store: store)
            }
            return state.pollInterval ?? (state.exchange == nil ? .seconds(8) : .seconds(2))
        } catch {
            if !Task.isCancelled { personalDeviceStatus = error.localizedDescription }
            return state.pollInterval ?? .seconds(20)
        }
    }

    private var canExchangePersonalKeys: Bool {
        handshakeRegistration == nil && isConnectionRouteEnabled(.icloud) && (phase == .idle || phase == .ended) && !cloudBusy
    }

    private func updatePersonalDevices(_ roster: [PersonalDevice]) async {
        personalDevices = roster.filter { $0.id != ownFingerprint }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        for device in personalDevices {
            guard !Task.isCancelled else { return }
            if let revision = device.revokedPairings?[ownFingerprint] {
                await applyPersonalRevocation(revision, from: device.id)
            }
        }
        #if os(macOS)
        for device in personalDevices where registeredPeerFingerprints.contains(device.id) {
            let connectedName = peerPublicKeys?.fingerprint == device.id ? peerDisplayName : nil
            rememberTerminalDeviceName(connectedName ?? device.name, for: device.id)
            markTerminalDeviceAsSameAccount(device.id)
        }
        #endif
    }

    private func pollPersonalExchange(store: any PersonalDeviceDirectoryStore) async throws {
        let state = personalDiscovery
        let previous = state.exchange
        let target = previous?.target ?? ownFingerprint
        let current = try await store.pendingExchange(target: target)
        try Task.checkCancellation()
        guard canExchangePersonalKeys else { return }
        if let previous, previous.id != current?.id {
            let approved = state.approvedID == previous.id
            clearPersonalPrompt()
            personalDeviceStatus = approved ? L("pairing.device.key.saved") : L("pairing.ended")
            return
        }
        guard var exchange = current else { return }
        guard state.dismissedExchangeID != exchange.id else { return }
        if exchange.target == ownFingerprint {
            guard role == .mac else { return }
            if !personalDevices.contains(where: { $0.id == exchange.source }) {
                let roster = try await store.devices()
                try Task.checkCancellation()
                await updatePersonalDevices(roster)
                try Task.checkCancellation()
                guard personalDevices.contains(where: { $0.id == exchange.source }) else {
                    throw PersonalDeviceDirectoryError.invalidDevice
                }
            }
            if exchange.targetCode == nil {
                guard (try? PairingIdentity.fingerprint(forPairingCode: exchange.sourceCode)) == exchange.source else {
                    throw PersonalDeviceDirectoryError.invalidExchange
                }
                exchange = try await store.respond(to: exchange, targetCode: ownCode)
                try Task.checkCancellation()
            }
        }
        guard canExchangePersonalKeys else { return }
        try presentPersonalExchange(exchange)
    }

    func startPersonalPairing(with device: PersonalDevice) {
        guard canExchangePersonalKeys, personalPairing == nil,
              device.kind == .mac, personalDevices.contains(where: { $0.id == device.id && $0.kind == .mac }) else { return }
        performPersonalAction(for: device.id) { store in
            // The comparison code covers the exchange id, so it must be this device's own random value.
            let id = UUID()
            let exchange = try await store.beginExchange(id: id, source: self.ownFingerprint, target: device.id,
                                                         sourceCode: self.ownCode)
            try Task.checkCancellation()
            guard self.canExchangePersonalKeys, exchange.id == id, exchange.source == self.ownFingerprint,
                  exchange.target == device.id else { throw PersonalDeviceDirectoryError.invalidExchange }
            try self.presentPersonalExchange(exchange)
        }
    }

    private func personalPrompt(for exchange: PersonalDeviceExchange) throws -> PersonalPairingPrompt {
        guard exchange.expiresAt > Date() else { throw PersonalDeviceDirectoryError.expired }
        let incoming = exchange.target == ownFingerprint
        let otherID = incoming ? exchange.source : exchange.target
        guard otherID != ownFingerprint,
              (incoming ? exchange.targetCode : exchange.sourceCode) == ownCode,
              try PairingIdentity.fingerprint(forPairingCode: exchange.sourceCode) == exchange.source else {
            throw PersonalDeviceDirectoryError.invalidExchange
        }
        var comparison: String?
        if let targetCode = exchange.targetCode {
            _ = try JIKAProtocolVersion.validateSelection(exchange.protocolVersion, offered: exchange.supportedProtocolVersions)
            guard try PairingIdentity.fingerprint(forPairingCode: targetCode) == exchange.target else {
                throw PersonalDeviceDirectoryError.invalidExchange
            }
            // The display binds the two independently checked keys to this particular exchange.
            let transcript = ["JIKA.personal.pairing.v1", exchange.id.uuidString, exchange.sourceCode, targetCode]
                .joined(separator: "\n")
            let digest = Array(SHA256.hash(data: Data(transcript.utf8)).prefix(12))
            comparison = stride(from: 0, to: digest.count, by: 2).map {
                String(format: "%02X%02X", digest[$0], digest[$0 + 1])
            }.joined(separator: " ")
        }
        let name = personalDevices.first { $0.id == otherID }?.name ?? (incoming ? L("connection.initiating.device") : "Mac")
        return PersonalPairingPrompt(peerName: name, comparisonCode: comparison,
                                    approved: personalDiscovery.approvedID == exchange.id, isIncoming: incoming)
    }

    private func presentPersonalExchange(_ exchange: PersonalDeviceExchange) throws {
        let prompt = try personalPrompt(for: exchange)
        let newlyReceived = personalDiscovery.exchange?.id != exchange.id && prompt.isIncoming
        personalDiscovery.exchange = exchange
        personalPairing = prompt
        personalDeviceStatus = nil
        if newlyReceived { onIncomingPersonalPairing?() }
    }

    func confirmPersonalPairing() {
        guard canExchangePersonalKeys, let exchange = personalDiscovery.exchange, let shown = personalPairing,
              shown.comparisonCode != nil, !shown.approved, let targetCode = exchange.targetCode else { return }
        performPersonalAction(for: shown.isIncoming ? exchange.source : exchange.target) { store in
            let acknowledged = try await store.acknowledge(exchange, by: self.ownFingerprint)
            try Task.checkCancellation()
            guard self.canExchangePersonalKeys, acknowledged.id == exchange.id, acknowledged.sourceCode == exchange.sourceCode,
                  acknowledged.targetCode == targetCode, try self.personalPrompt(for: acknowledged).comparisonCode == shown.comparisonCode,
                  shown.isIncoming ? acknowledged.targetApproved : acknowledged.sourceApproved else {
                throw PersonalDeviceDirectoryError.invalidExchange
            }
            try self.savePairingCode(shown.isIncoming ? exchange.sourceCode : targetCode, pairingRevision: exchange.id)
            self.personalDiscovery.published = false
            #if os(macOS)
            let fingerprint = shown.isIncoming ? exchange.source : exchange.target
            self.rememberTerminalDeviceName(shown.peerName, for: fingerprint)
            self.markTerminalDeviceAsSameAccount(fingerprint)
            #endif
            self.personalDiscovery.approvedID = exchange.id
            if acknowledged.sourceApproved && acknowledged.targetApproved {
                self.clearPersonalPrompt()
                self.personalDeviceStatus = L("pairing.device.completed")
            } else {
                try self.presentPersonalExchange(acknowledged)
            }
        }
    }

    func cancelPersonalPairing() {
        guard let exchange = personalDiscovery.exchange else { return }
        performPersonalAction(for: exchange.source == ownFingerprint ? exchange.target : exchange.source) { store in
            try await store.cancel(exchange, by: self.ownFingerprint)
            try Task.checkCancellation()
            self.clearPersonalPrompt()
            self.personalDeviceStatus = L("pairing.confirmation.ended")
        }
    }

    private func clearPersonalPrompt() {
        personalDiscovery.exchange = nil
        personalDiscovery.approvedID = nil
        personalPairing = nil
    }

    private func performPersonalAction(for fingerprint: String, _ action: @escaping @MainActor (any PersonalDeviceDirectoryStore) async throws -> Void) {
        let state = personalDiscovery
        guard isConnectionRouteEnabled(.icloud), state.action == nil, let store = state.store else { return }
        state.poll?.cancel()
        personalDiscoveryBusy = true
        state.actionPeer = fingerprint
        state.action = Task {
            do { try await action(store) }
            catch {
                guard !Task.isCancelled else { return }
                self.personalDeviceStatus = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            state.action = nil
            state.actionPeer = nil
            self.personalDiscoveryBusy = false
            self.schedulePersonalPoll()
        }
    }
}
