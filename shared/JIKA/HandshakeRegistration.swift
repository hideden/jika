import Combine
import CryptoKit
import Foundation

/// One single-use Mac invitation or one client attempt. No claim is restored from disk.
@MainActor
final class HandshakeRegistration: ObservableObject, Identifiable {
    enum State: Equatable {
        case connecting, inviting, comparing(String), approved, saving, complete, handedToPush, failed(String)
    }

    let id = UUID()
    let invitation: HandshakeInvite
    let hosting: Bool
    let server: SignalingHost
    let selectedEndpoint: URL?
    let initialRegistrations: [String: UUID]
    let localPush: KeyExchangeBridge.Registration?
    var setsUpPush: Bool { hosting ? proof?.wantsPush == true : localPush != nil }
    let listeningKey: Curve25519.Signing.PrivateKey?
    @Published private(set) var state = State.connecting
    private let identity: PairingIdentity
    private weak var model: SessionModel?
    private var proof: HandshakeInvite.Proof?
    var approvedRevision: UUID? { proof?.challenge }

    /// Only display the identities from the verified invitation and this attempt's signed proof.
    /// Keep the same code visible while waiting for the other device's approval.
    var fingerprintCheck: (code: String, local: String, peer: String)? {
        guard let proof else { return nil }
        let code: String
        switch state {
        case .comparing(let value): code = value
        case .approved:
            guard let value = try? invitation.comparison(proof) else { return nil }
            code = value
        default: return nil
        }
        let peer = hosting ? (try? PairingIdentity.fingerprint(forPairingCode: proof.caller)) : invitation.card.fingerprint
        guard let peer else { return nil }
        return (code, identity.fingerprint, peer)
    }

    private var expiry: Task<Void, Never>?
    private var client: Task<Void, Never>?

    init(model: SessionModel, identity: PairingIdentity, invitation: HandshakeInvite,
         server: SignalingHost, listeningKey: Curve25519.Signing.PrivateKey? = nil) throws {
        initialRegistrations = try identity.registeredPeerDataStoreIdentifiers()
        self.model = model
        self.identity = identity
        self.invitation = invitation
        self.server = server
        selectedEndpoint = model.signalBook.enrollmentEndpoint
        localPush = invitation.push == nil ? nil : model.registrationPushDestination
        hosting = listeningKey != nil
        self.listeningKey = listeningKey
    }

    deinit {
        expiry?.cancel()
        client?.cancel()
    }

    func start() {
        let delay = max(0, min(HandshakeInvite.lifetime, invitation.expires.timeIntervalSinceNow))
        expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.fail(HandshakeIssue.expired)
        }
        if !hosting { request() }
    }

    private func activeModel() throws -> SessionModel {
        try Task.checkCancellation()
        guard let model, model.handshakeRegistration === self,
              model.isHandshakeAllowed(self), model.ownFingerprint == identity.fingerprint else {
            throw HandshakeIssue.cancelled
        }
        guard invitation.expires > Date() else { throw HandshakeIssue.expired }
        if state == .approved, let proof {
            let peer = hosting ? try PairingIdentity.fingerprint(forPairingCode: proof.caller) : invitation.card.fingerprint
            guard try identity.registeredPeerDataStoreIdentifiers()[peer] == initialRegistrations[peer] else {
                fail(HandshakeIssue.cancelled)
                throw HandshakeIssue.cancelled
            }
        }
        return model
    }

    func confirm() {
        guard case .comparing = state, let proof else { return }
        do { _ = try activeModel() } catch { fail(error); return }
        state = .approved
        if hosting { return }
        client = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // No token or permanent grant is sent during the comparison.
                // Both sides must approve before the Mac asks for an answer grant.
                var grant: APNSGateway.Envelope?
                while true {
                    let response = try await exchangeWithRetry(.confirm, proof: proof, grant: grant)
                    guard response.proof == proof else { throw HandshakeIssue.invalid }
                    if response.step == .declined { throw HandshakeIssue.declined }
                    if response.step == .pending {
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    if response.step == .readyForPush {
                        guard grant == nil, let localPush else { throw HandshakeIssue.invalid }
                        _ = try activeModel()
                        grant = try APNSGateway.registrationGrant(identity: identity, peerCode: invitation.owner,
                                                                  local: localPush, repliesOnly: true)
                        continue
                    }
                    guard response.step == .stored, (grant != nil) == setsUpPush else { throw HandshakeIssue.invalid }
                    let model = try activeModel()
                    try model.commitHandshake(self, peerCode: invitation.owner, grant: response.grant)
                    finish(.complete)
                    return
                }
            } catch { fail(error) }
        }
    }

    func handoffToPush() {
        guard hosting, state == .inviting, model?.handshakeRegistration === self else { return }
        finish(.handedToPush)
    }

    func cancel() {
        guard model?.handshakeRegistration === self else { return }
        fail(HandshakeIssue.cancelled)
    }

    func fail(_ error: Error) {
        guard model?.handshakeRegistration === self else { return }
        // An acknowledged local commit is never rolled back just because the
        // final reply was lost. A new invitation can complete that same pair.
        finish(.failed(error.localizedDescription))
    }

    private func finish(_ result: State) {
        client?.cancel()
        client = nil
        expiry?.cancel()
        expiry = nil
        state = result
        #if os(macOS)
        receipt = nil
        #endif
        model?.endHandshake(self)
    }

    private func request() {
        client = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let hello = try invitation.request(by: identity, wantsPush: localPush != nil)
                let response = try await exchangeWithRetry(.hello, proof: hello)
                var original = response.proof
                original.challenge = nil
                guard original == hello else { throw HandshakeIssue.invalid }
                if response.step == .busy { throw HandshakeIssue.inUse }
                if response.step == .declined { throw HandshakeIssue.declined }
                guard response.step == .challenge else { throw HandshakeIssue.invalid }
                proof = response.proof
                state = .comparing(try invitation.comparison(response.proof))
            } catch { fail(error) }
        }
    }

    // A listener may reconnect while either person is comparing codes.
    // Retry only the original signed attempt on the exact same endpoint.
    private func exchangeWithRetry(_ step: HandshakeInvite.Step, proof: HandshakeInvite.Proof,
                                   grant: APNSGateway.Envelope? = nil) async throws -> HandshakeInvite.Message {
        var retries = 0
        while true {
            do { return try await exchange(step, proof: proof, grant: grant) }
            catch let failure as SignalingProblem {
                guard [.offline, .unavailable, .timeout].contains(failure), retries < 3 else {
                    if failure == .offline { throw HandshakeIssue.unavailable }
                    throw failure
                }
                _ = try activeModel()
                let delay = step == .hello ? 250 : 1_000
                try await Task.sleep(for: .milliseconds(delay << retries))
                retries += 1
            }
        }
    }

    private func exchange(_ step: HandshakeInvite.Step, proof: HandshakeInvite.Proof,
                          grant: APNSGateway.Envelope?) async throws -> HandshakeInvite.Message {
        _ = try activeModel()
        let card = invitation.card
        try SignalingServer.checkTestNetwork(card.endpoint)
        let token = try invitation.seal(step, proof: proof, by: identity, grant: grant)
        let response: String
        do {
            response = try await SignalSocket.exchange(endpoint: card.endpoint, room: card.room,
                pass: try SignalingServer.validatedPass(server.pass, for: card.endpoint), invite: card.invite,
                signal: token, key: invitation.admissionKey, onAck: {})
        } catch { throw SignalingProblem.transport(error) }
        _ = try activeModel()
        return try invitation.open(response, by: identity, fromHost: true)
    }

    #if os(macOS)
    private var confirming = false
    private var requestedGrant = false
    private var receipt: (token: String, fingerprint: String, registration: UUID, grant: APNSGateway.Envelope?)?

    func listenerReady() {
        if hosting, state == .connecting { state = .inviting }
    }

    func answer(_ token: String) async throws -> String {
        _ = try activeModel()
        guard hosting else { throw HandshakeIssue.invalid }
        let message = try invitation.open(token, by: identity, fromHost: false)
        let request = message.proof
        switch message.step {
        case .hello:
            // The first verified attempt claims this invitation on the main
            // actor, without yielding. A retry cannot change the comparison.
            if let proof {
                var original = proof
                original.challenge = nil
                if original == request, state != .saving {
                    return try invitation.seal(.challenge, proof: proof, by: identity)
                }
                var refused = request
                refused.challenge = UUID()
                return try invitation.seal(.busy, proof: refused, by: identity)
            }
            guard state == .inviting else { throw HandshakeIssue.inUse }
            var bound = request
            bound.challenge = UUID()
            let comparison = try invitation.comparison(bound)
            let challenge = try invitation.seal(.challenge, proof: bound, by: identity)
            proof = bound
            state = .comparing(comparison)
            return challenge
        case .confirm:
            guard request == proof else { throw HandshakeIssue.invalid }
            guard !confirming else { throw HandshakeIssue.inUse }
            confirming = true
            defer { confirming = false }
            // A listener may restart after the local commit but before send.
            // Only the original attempt may recover its own receipt, and
            // only while the exact registration still exists.
            if state == .saving, let receipt {
                guard message.grant == receipt.grant,
                      identity.browserDataStoreIdentifier(for: receipt.fingerprint) == receipt.registration else {
                    throw HandshakeIssue.cancelled
                }
                return receipt.token
            }
            guard message.grant == nil || requestedGrant else { throw HandshakeIssue.invalid }
            let until = ContinuousClock.now + .seconds(15)
            while case .comparing = state {
                _ = try activeModel()
                if ContinuousClock.now >= until {
                    return try invitation.seal(.pending, proof: request, by: identity)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let model = try activeModel()
            guard state == .approved else { throw HandshakeIssue.invalid }
            let peer = try PairingIdentity.fingerprint(forPairingCode: request.caller)
            let grant: APNSGateway.Envelope?
            if request.wantsPush == true {
                guard let localPush else { throw HandshakeIssue.invalid }
                guard message.grant != nil else {
                    requestedGrant = true
                    return try invitation.seal(.readyForPush, proof: request, by: identity)
                }
                grant = try APNSGateway.registrationGrant(identity: identity, peerCode: request.caller,
                                                           local: localPush, repliesOnly: false)
            } else {
                grant = nil
            }
            let response = try invitation.seal(.stored, proof: request, by: identity, grant: grant)
            do {
                try model.commitHandshake(self, peerCode: request.caller, grant: message.grant)
                guard let saved = identity.browserDataStoreIdentifier(for: peer) else { throw PairingError.missingPeer }
                receipt = (response, peer, saved, message.grant)
                state = .saving
                return response
            } catch { fail(error); throw error }
        default: throw HandshakeIssue.invalid
        }
    }

    func didSend(_ token: String) {
        guard hosting, state == .saving, receipt?.token == token,
              model?.handshakeRegistration === self else { return }
        // Retire the invitation's temporary key as soon as the receipt leaves.
        finish(.complete)
    }
    #endif
}
