import Foundation
import Network

/// Hints are process-local and keyed by a registration, not by a name or an IP.
/// A different network, a new pairing or a change to the selected service wins.
@MainActor
final class RecentConnectionRoutes {
    struct Hint: Equatable {
        let route: ConnectionRoute
        let localType: String
        let remoteType: String
        let failedLocal: LocalDirectRoute?
        let supportsFullRetry: Bool
        let endpoint: URL?

        // A mixed or peer-reflexive pair cannot safely predict which endpoint
        // must punch through NAT. Gather the full set for those connections.
        var reducedPath: JIKAProtocolSDP.ResumePath? {
            guard supportsFullRetry, route == .apns || route == .icloud, localType == remoteType else { return nil }
            return JIKAProtocolSDP.ResumePath(rawValue: localType)
        }
    }

    private struct Key: Hashable {
        let registration: UUID
        let outgoing: Bool
    }

    private struct Entry {
        let id: UUID
        let network: Int
        let hint: Hint
        var expires: ContinuousClock.Instant?
    }

    private static var networkRevision = 0
    private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in Task { @MainActor in networkRevision &+= 1 } }
        monitor.start(queue: DispatchQueue(label: "dev.hideden.jika.recent-path"))
        return monitor
    }()

    /// Compare the current path and the actual interface addresses on resume.
    /// The latter can change before a suspended path monitor delivers an event.
    private static func currentNetwork() -> Int? {
        let path = monitor.currentPath
        guard path.status == .satisfied else { return nil }
        let addresses = LANInterfaceAddresses.current().onDevice.sorted()
        guard !addresses.isEmpty else { return nil }
        var hash = Hasher()
        hash.combine(networkRevision)
        hash.combine(addresses)
        hash.combine(path.gateways.map { String(describing: $0) }.sorted())
        hash.combine(path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted())
        hash.combine(path.supportsIPv4)
        hash.combine(path.supportsIPv6)
        hash.combine(path.isExpensive)
        hash.combine(path.isConstrained)
        return hash.finalize()
    }

    private var entries: [Key: Entry] = [:]
    private var cleanup: Task<Void, Never>?
    private let now: () -> ContinuousClock.Instant
    private let network: () -> Int?

    init(now: @escaping () -> ContinuousClock.Instant = { .now }, network: (() -> Int?)? = nil) {
        self.now = now
        self.network = network ?? { Self.currentNetwork() }
        if network == nil { _ = Self.monitor }
    }

    deinit { cleanup?.cancel() }

    func connected(registration: UUID, outgoing: Bool, id: UUID, route: ConnectionRoute, pair: String,
                   failedLocal: LocalDirectRoute?, supportsFullRetry: Bool, endpoint: URL?) {
        let key = Key(registration: registration, outgoing: outgoing)
        let parts = pair.split(separator: " ")
        guard let network = network(), parts.count == 5, parts[0] == "UDP", parts[3] == "↔",
              [parts[2], parts[4]].allSatisfy({ ["host", "srflx", "prflx"].contains(String($0)) }) else {
            entries[key] = nil
            return
        }
        let hint = Hint(route: route, localType: String(parts[2]), remoteType: String(parts[4]),
                        failedLocal: failedLocal, supportsFullRetry: supportsFullRetry, endpoint: endpoint)
        entries[key] = Entry(id: id, network: network, hint: hint)
    }

    func disconnected(registration: UUID, outgoing: Bool, id: UUID) {
        let key = Key(registration: registration, outgoing: outgoing)
        guard let entry = entries[key], entry.id == id, entry.expires == nil else { return }
        entries[key]?.expires = now() + .seconds(600)
        scheduleCleanup()
    }

    private func scheduleCleanup() {
        cleanup?.cancel()
        let time = now()
        entries = entries.filter { $0.value.expires.map { time < $0 } ?? true }
        guard let next = entries.values.compactMap(\.expires).min() else { return }
        cleanup = Task { [weak self] in
            do { try await Task.sleep(for: time.duration(to: next)) } catch { return }
            self?.scheduleCleanup()
        }
    }

    func hint(registration: UUID, outgoing: Bool, replacing: UUID? = nil) -> Hint? {
        let key = Key(registration: registration, outgoing: outgoing)
        guard let entry = entries[key] else { return nil }
        guard entry.network == network(), entry.expires.map({ now() < $0 }) ?? true else {
            entries[key] = nil
            return nil
        }
        // The receiver can still see a connected session until the signed
        // handoff arrives. Only an exact match may refer to that live session.
        guard entry.expires != nil || replacing == entry.id else { return nil }
        if let replacing, replacing != entry.id { return nil }
        return entry.hint
    }
}
