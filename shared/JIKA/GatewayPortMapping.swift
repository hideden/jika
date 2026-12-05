import Foundation
import Network
#if os(macOS)
import SystemConfiguration
#endif

struct GatewayPortLease: Sendable {
    let externalAddress: String
    let externalPort: UInt16
    let lifetime: UInt32
    let method: String
    let renew: @Sendable () async -> Bool
    let remove: @Sendable () async -> Void
}

enum GatewayMappingAttempt: Sendable {
    case unavailable
    case uncertain
    case granted(GatewayPortLease)
}

/// Prospective endpoints are derived from local ICE evidence without contacting the router.
struct GatewayMappingPlan: Equatable {
    let address: String
    let externalPort: UInt16

    static let maximumCount = 3

    static func candidates(localSDP: String) -> [Self] {
        guard localSDP.utf8.count <= JIKAProtocolSDP.maximumSDPBytes else { return [] }
        let ordinary = localSDP.split(whereSeparator: \.isNewline).compactMap { line -> (ip: String, port: UInt16, type: Substring)? in
            guard line.hasPrefix("a=candidate:") else { return nil }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp",
                  fields[6] == "typ", let port = UInt16(fields[5]) else { return nil }
            return (String(fields[4]), port, fields[7])
        }
        guard ordinary.count < 64 else { return [] }
        let limit = min(maximumCount, 64 - ordinary.count)
        var withoutLegacyPort = [Self]()
        for base in ordinary where base.type == "srflx" && base.port >= 1024 {
            guard !base.ip.contains(":"), LANInterfaceAddresses.globalIP(base.ip) == base.ip else { continue }
            let choices = (UInt16(1)...3).compactMap { offset -> Self? in
                let port = base.port ^ offset
                guard !ordinary.contains(where: { $0.ip == base.ip && $0.port == port }) else { return nil }
                return Self(address: base.ip, externalPort: port)
            }
            // A version-one peer recognizes only the XOR-1 endpoint. Prefer the
            // same anchor it would have used even when an earlier anchor has room.
            if choices.first?.externalPort == (base.port ^ 1) { return Array(choices.prefix(limit)) }
            if withoutLegacyPort.isEmpty { withoutLegacyPort = Array(choices.prefix(limit)) }
        }
        return withoutLegacyPort
    }
}

struct GatewayLANRoute: Equatable {
    let gateway: String
    let localAddress: String

    static func current(toward publicAddress: String) async -> Self? {
        guard let local = LANInterfaceAddresses.routeSource(to: publicAddress, port: 3478) else { return nil }
        let interfaces = LANInterfaceAddresses.current()
        #if os(macOS)
        guard let store = SCDynamicStoreCreate(nil, "JIKA ICE gateway" as CFString, nil, nil),
              let state = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let gateway = state[kSCPropNetIPv4Router as String] as? String else { return nil }
        let gateways = [gateway]
        #else
        let monitor = NWPathMonitor()
        let (stream, continuation) = AsyncStream<NWPath>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let queue = DispatchQueue(label: "dev.hideden.jika.gateway-path")
        monitor.pathUpdateHandler = { path in continuation.yield(path); continuation.finish() }
        monitor.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 1) { continuation.finish() }
        defer { monitor.cancel() }
        var iterator = stream.makeAsyncIterator()
        guard let path = await iterator.next(), path.status == .satisfied,
              path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) else { return nil }
        let gateways = path.gateways.compactMap { endpoint -> String? in
            guard case let .hostPort(.ipv4(address), _) = endpoint else { return nil }
            return address.rawValue.map(String.init).joined(separator: ".")
        }
        #endif
        let matched = Set(gateways.filter { interfaces.sharesLAN(local: local, peer: $0) && $0 != local })
        guard matched.count == 1, let gatewayIP = matched.first else { return nil }
        return Self(gateway: gatewayIP, localAddress: local)
    }
}

/// Owns one WebRTC generation. Cancellation also covers a late grant from an in-flight router request.
@MainActor
final class GatewayMappingSession {
    typealias Route = (String) async -> GatewayLANRoute?
    typealias Prove = (String, String) async -> UInt16?
    typealias MayContinue = @MainActor @Sendable () -> Bool
    typealias Allocate = (GatewayLANRoute, UInt16, GatewayMappingPlan, @escaping MayContinue) async -> GatewayMappingAttempt
    nonisolated static let requestedLifetime: UInt32 = 120

    private struct SocketKey: Hashable {
        let gateway: String
        let address: String
        let port: UInt16
    }
    // NAT-PMP identifies a mapping only by the internal UDP endpoint. A retiring
    // session must finish deleting its lease before another session can reuse it.
    private static var claimedSockets = Set<SocketKey>()
    private static var uncertainUntil = [SocketKey: ContinuousClock.Instant]()
    private let route: Route
    private let prove: Prove
    private let allocate: Allocate
    private var prepared: (plans: [GatewayMappingPlan], sdp: String)?
    private var observation: Task<Void, Never>?
    private var differingPortsAddress: String?
    private var worker: Task<Void, Never>?
    private enum ConnectionState { case checking, iceConnected, verified }
    private var connectionState = ConnectionState.checking

    init(route: @escaping Route = GatewayLANRoute.current,
         prove: @escaping Prove = { await LocalICEPortProof.verifiedPort(in: $0, address: $1, includeRelatedPorts: true) },
         allocate: @escaping Allocate = GatewayMappingSession.allocateLease) {
        self.route = route
        self.prove = prove
        self.allocate = allocate
    }

    func observePorts(for stunURL: String?,
                      using probe: @escaping @Sendable () async -> String? = { await STUNPortObservation.differingPortsAddress() }) {
        let server = stunURL?.lowercased()
        guard observation == nil,
              server == STUNPortObservation.primaryURL || server == "stun:stun.cloudflare.com" else { return }
        observation = Task { [weak self] in
            let address = await probe()
            guard !Task.isCancelled else { return }
            self?.differingPortsAddress = address
        }
    }

    /// A sample from another UDP socket can only influence priority, and only on
    /// the same public IPv4 as WebKit's own candidate for this generation.
    var hasPortDifferenceHint: Bool {
        guard let address = prepared?.plans.first?.address, let differingPortsAddress else { return false }
        return address == differingPortsAddress
    }

    func prepare(_ sdp: String) -> [String] {
        guard worker == nil, connectionState == .checking else { return [] }
        let plans = GatewayMappingPlan.candidates(localSDP: sdp)
        prepared = plans.isEmpty ? nil : (plans, sdp)
        return plans.map { "\($0.address):\($0.externalPort)" }
    }

    func iceConnected() {
        // The successful ICE path may already depend on a grant in flight. Stop
        // starting new allocations, but keep that grant until the channel verifies.
        if connectionState == .checking { connectionState = .iceConnected }
    }

    func didConnect() { connectionState = .verified }

    /// Only the negotiated prefix may be opened. The peer never specifies a router target.
    func open(candidateCount: Int = 1) async -> Bool {
        guard connectionState == .checking, worker == nil, let (plans, sdp) = prepared,
              candidateCount > 0, candidateCount <= plans.count, let address = plans.first?.address else { return false }
        let advertised = plans.prefix(candidateCount)
        prepared = nil
        return await withCheckedContinuation { result in
            worker = Task { [weak self, route, prove, allocate] in
                guard !Task.isCancelled, let lan = await route(address),
                      !Task.isCancelled, let port = await prove(sdp, lan.localAddress) else {
                    GuestDiagnostics.record("gateway.mapping.no-verified-socket")
                    result.resume(returning: false)
                    return
                }
                let key = SocketKey(gateway: lan.gateway, address: lan.localAddress, port: port)
                let now = ContinuousClock.now
                Self.uncertainUntil = Self.uncertainUntil.filter { $0.value > now }
                let mayContinue: MayContinue = { [weak self] in self?.connectionState == .checking && !Task.isCancelled }
                guard mayContinue(), Self.uncertainUntil[key] == nil, Self.claimedSockets.insert(key).inserted else {
                    result.resume(returning: false)
                    return
                }
                defer { Self.claimedSockets.remove(key) }
                let attempt = await Self.selectLease(advertised, lan: lan, port: port, route: route,
                                                     allocate: allocate, mayContinue: mayContinue)
                guard case let .granted(lease) = attempt else {
                    if case .uncertain = attempt {
                        // A lost reply can hide a live mapping. Even a new session must wait
                        // before requesting another lease for this same internal endpoint.
                        Self.uncertainUntil[key] = .now + .seconds(Self.requestedLifetime)
                        GuestDiagnostics.record("gateway.mapping.uncertain")
                    } else {
                        GuestDiagnostics.record("gateway.mapping.unavailable")
                    }
                    result.resume(returning: false)
                    return
                }
                guard !Task.isCancelled else {
                    await Task { await lease.remove() }.value
                    result.resume(returning: false)
                    return
                }
                result.resume(returning: true)
                if let index = advertised.firstIndex(where: { $0.externalPort == lease.externalPort }) {
                    GuestDiagnostics.record("gateway.mapping.open \(lease.method) candidate=\(index + 1)/\(advertised.count)")
                }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(Int(lease.lifetime) * 500)) } catch { break }
                    guard self?.connectionState == .verified, await route(address) == lan, !Task.isCancelled,
                          await lease.renew() else { break }
                }
                await Task { await lease.remove() }.value
                GuestDiagnostics.record("gateway.mapping.release \(lease.method)")
            }
        }
    }

    private static func selectLease(_ advertised: ArraySlice<GatewayMappingPlan>, lan: GatewayLANRoute,
                                    port: UInt16, route: Route, allocate: Allocate,
                                    mayContinue: @escaping MayContinue) async -> GatewayMappingAttempt {
        for (index, plan) in advertised.enumerated() {
            guard mayContinue() else { break }
            if index > 0 {
                guard await route(plan.address) == lan, mayContinue() else { break }
            }
            let attempt = await allocate(lan, port, plan, mayContinue)
            switch attempt {
            case .unavailable:
                continue
            case .uncertain:
                return .uncertain
            case let .granted(lease):
                // NAT-PMP can return another suggested port from this very exchange.
                let known = advertised.contains { $0.address == lease.externalAddress && $0.externalPort == lease.externalPort }
                if known, (1...requestedLifetime).contains(lease.lifetime), !Task.isCancelled {
                    return .granted(lease)
                }
                // remove() is best effort. Do not create another rule after a mismatch.
                await Task { await lease.remove() }.value
                return .uncertain
            }
        }
        return .unavailable
    }

    func stop() {
        prepared = nil
        observation?.cancel()
        observation = nil
        differingPortsAddress = nil
        worker?.cancel()
    }

    deinit {
        observation?.cancel()
        worker?.cancel()
    }

    nonisolated private static func allocateLease(_ lan: GatewayLANRoute, _ port: UInt16, _ plan: GatewayMappingPlan,
                                                  mayContinue: @escaping MayContinue) async -> GatewayMappingAttempt {
        let attempt = await GatewayDatagramMapper.attempt(gateway: lan.gateway, localAddress: lan.localAddress,
                                                          internalPort: port, suggestedExternalPort: plan.externalPort,
                                                          suggestedExternalAddress: plan.address, lifetime: requestedLifetime)
        guard case .unavailable = attempt, await mayContinue() else { return attempt }
        return await UPnPPortMapper.attempt(gateway: lan.gateway, localAddress: lan.localAddress,
                                            internalPort: port, suggestedExternalPort: plan.externalPort,
                                            suggestedExternalAddress: plan.address, lifetime: requestedLifetime)
    }
}
