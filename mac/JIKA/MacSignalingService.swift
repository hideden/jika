import AppKit
import Combine
import CryptoKit
import Network

/// One network monitor per Mac. The official service uses one private room
/// per receiving pair. A custom server multiplexes authorized peers in one room.
@MainActor
final class MacSignalingService {
    struct Peer: Equatable {
        let fingerprint: String
        let registration: UUID
    }

    struct Plan: Equatable {
        let host: SignalingHost
        let card: SignalingCard
        let key: Curve25519.Signing.PrivateKey
        var peers = [String: Peer]()
        var inviteKey: String?
        var allowed: [String] { (Array(peers.keys) + [inviteKey].compactMap { $0 }).sorted() }

        static func == (lhs: Self, rhs: Self) -> Bool {
            // The same room can issue different valid invitation signatures.
            lhs.host == rhs.host && lhs.card.room == rhs.card.room &&
                lhs.card.fingerprint == rhs.card.fingerprint && lhs.peers == rhs.peers && lhs.inviteKey == rhs.inviteKey
        }
    }

    private final class Subscription {
        let plan: Plan
        var status = SessionModel.SignalStatus.connecting
        var task: Task<Void, Never>?

        init(_ plan: Plan) { self.plan = plan }
        deinit { task?.cancel() }
    }

    private weak var model: SessionModel?
    private var subscriptions = [String: Subscription]()
    private var pathMonitor: NWPathMonitor?
    private var wake: AnyCancellable?
    private var sleep: AnyCancellable?
    private var restart: Task<Void, Never>?
    private var suspended = false

    init(model: SessionModel) { self.model = model }

    deinit {
        pathMonitor?.cancel()
        restart?.cancel()
    }

    func stop() {
        for item in subscriptions.values { item.task?.cancel() }
        subscriptions.removeAll()
        restart?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        wake = nil
        sleep = nil
        suspended = false
    }

    func listen(_ plans: [String: Plan], force: Bool) {
        guard !suspended else { return }
        for room in subscriptions.keys.filter({ plans[$0] == nil }) {
            subscriptions.removeValue(forKey: room)?.task?.cancel()
        }
        observeReachability()
        for (room, plan) in plans {
            let previous = subscriptions[room]
            if let previous, !force, previous.plan == plan, previous.task?.isCancelled != true { continue }
            previous?.task?.cancel()
            let item = Subscription(plan)
            subscriptions[room] = item
            item.task = Task { [weak self, weak item, prior = previous?.task] in
                await prior?.value
                guard !Task.isCancelled, item != nil else { return }
                do {
                    try await MacSignalListener.run(endpoint: plan.host.endpoint, key: plan.key,
                        peers: plan.allowed, pass: plan.host.pass, invite: plan.card.invite,
                        incremental: { [weak self, weak item] caller, signal, ack, stream in
                            guard let self, let item, subscriptions[room] === item,
                                  let model, let peer = plan.peers[caller] else { return nil }
                            return try await model.answerServerOffer(signal, from: peer, stream: stream, acknowledge: ack)
                        }, didAnswer: { [weak self, weak item] caller, reply in
                            guard let self, let item, subscriptions[room] === item, plan.inviteKey == caller,
                                  let registration = model?.handshakeRegistration, registration.hosting,
                                  registration.invitation.callerKey == caller else { return }
                            registration.didSend(reply)
                        }, changed: { [weak self, weak item] state in
                            guard let self, let item, subscriptions[room] === item, !Task.isCancelled else { return }
                            switch state {
                            case .connecting: item.status = .connecting
                            case .listening:
                                item.status = .listening
                                if let invite = plan.inviteKey, let registration = model?.handshakeRegistration,
                                   registration.invitation.callerKey == invite { registration.listenerReady() }
                            case .retrying: item.status = .retrying
                            case .stopped: return
                            }
                            publishStatus()
                        }, handle: { [weak self, weak item] caller, signal, ack in
                            guard let self, let item, subscriptions[room] === item, let model else { return nil }
                            if plan.inviteKey == caller {
                                guard let registration = model.handshakeRegistration, registration.hosting,
                                      registration.invitation.callerKey == caller else { return nil }
                                return try await registration.answer(signal)
                            }
                            guard let peer = plan.peers[caller] else { return nil }
                            return try await model.answerServerOffer(signal, from: peer, acknowledge: ack)
                        })
                } catch {
                    guard let self, let item, subscriptions[room] === item, !Task.isCancelled else { return }
                    item.status = .failed(SignalingProblem.transport(error))
                    publishStatus()
                    if let invite = plan.inviteKey, let registration = model?.handshakeRegistration,
                       registration.invitation.callerKey == invite { registration.fail(SignalingProblem.transport(error)) }
                }
            }
        }
        publishStatus()
    }

    private func publishStatus() {
        let states = subscriptions.values.map(\.status)
        let ready = states.filter { $0 == .listening }.count
        if states.isEmpty { model?.setSignalStatus(.off) }
        else if ready == states.count { model?.setSignalStatus(.listening) }
        else if states.contains(.connecting) { model?.setSignalStatus(.connecting) }
        else if ready > 0 { model?.setSignalStatus(.partial) }
        else if states.contains(.retrying) { model?.setSignalStatus(.retrying) }
        else if let failure = states.first { model?.setSignalStatus(failure) }
    }

    private func observeReachability() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        let center = NSWorkspace.shared.notificationCenter
        sleep = center.publisher(for: NSWorkspace.willSleepNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                suspended = true
                restart?.cancel()
                for item in subscriptions.values {
                    if case .failed = item.status { continue }
                    item.task?.cancel()
                }
                model?.setSignalStatus(.retrying)
            }
        wake = center.publisher(for: NSWorkspace.didWakeNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.suspended = false
                self?.scheduleRestart()
            }
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            Task { @MainActor in
                guard let self, let monitor, self.pathMonitor === monitor else { return }
                // The initial path is delivered after the subscription begins.
                if !self.receivedInitialPath { self.receivedInitialPath = true; return }
                if path.status == .satisfied { self.scheduleRestart() }
            }
        }
        receivedInitialPath = false
        monitor.start(queue: DispatchQueue(label: "dev.hideden.jika.signaling.path"))
    }

    private var receivedInitialPath = false

    private func scheduleRestart() {
        guard !suspended, !subscriptions.isEmpty else { return }
        restart?.cancel()
        restart = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard let self, !suspended else { return }
            for item in subscriptions.values {
                if case .failed = item.status { continue }
                item.task?.cancel()
            }
            model?.refreshSignalReception()
        }
    }
}
