import Foundation

/// One short authorization per registration. Only the same authenticated caller
/// and exchange route can take the next step. A normal ICE failure may already
/// have torn down the first SessionModel by the time the retry arrives.
@MainActor
final class MacTURNHost {
    struct Peer: Equatable {
        let registration: UUID
        let route: ConnectionRoute
        let endpoint: URL?
    }

    enum Step { case request, connect }

    private struct Grant {
        let peer: Peer
        let previous: UUID
        let revision: String
        let expires: ContinuousClock.Instant
        let step: Step
    }

    private var grants: [UUID: Grant] = [:]
    private let store: MacTURNStore
    private let now: () -> ContinuousClock.Instant

    init(store: MacTURNStore, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.store = store
        self.now = now
    }

    func offer(to peer: Peer, id: UUID) -> Bool {
        grants = grants.filter { $0.value.expires > now() }
        guard [.signaling, .icloud, .apns].contains(peer.route), store.enabled,
              let revision = store.revision else { return false }
        grants[peer.registration] = Grant(peer: peer, previous: id, revision: revision,
                                          expires: now() + .seconds(180), step: .request)
        return true
    }

    func cancel(registration: UUID, id: UUID) {
        if grants[registration]?.previous == id { grants[registration] = nil }
    }

    func beginDirectAttempt(for registration: UUID) {
        grants[registration] = nil
    }

    func permits(_ step: Step, for peer: Peer, replacing id: UUID?) -> Bool {
        guard let grant = grants[peer.registration], grant.step == step, grant.peer == peer,
              grant.previous == id, grant.expires > now() else { return false }
        return store.enabled && store.revision == grant.revision
    }

    func issue(_ step: Step, for peer: Peer, replacing id: UUID?, next: UUID) async throws -> TURNServer? {
        guard permits(step, for: peer, replacing: id),
              let grant = grants.removeValue(forKey: peer.registration),
              let config = try store.load() else { throw TURNError.unavailable }
        let server: TURNServer?
        if case .fixed = config, step == .request {
            server = nil
        } else {
            server = try await config.issue()
        }
        try Task.checkCancellation()
        guard store.enabled, grant.revision == store.revision, grants[peer.registration] == nil,
              grant.expires > now() else { throw TURNError.unavailable }
        if step == .request {
            grants[peer.registration] = Grant(peer: peer, previous: next, revision: grant.revision,
                                              expires: now() + .seconds(90), step: .connect)
        }
        return server
    }
}
