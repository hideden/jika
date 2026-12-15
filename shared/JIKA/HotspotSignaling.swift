import Combine
import Darwin
import Foundation
import Network
#if os(macOS)
import SystemConfiguration
import dnssd
#endif

/// Bonjour locates the peer's TCP signaling port. PairingIdentity authenticates the
/// offer and answer carried over it, and WebRTC owns the resulting data channel.
@MainActor
enum HotspotSignaling {
    static let serviceType = "_jika._tcp"
    private static let domain = "local."

    static func serviceName(for fingerprint: String) -> String {
        "jika-" + fingerprint.lowercased()
    }

    private static let routeChallenge = "JIKA-LOCAL/1?"

    static func routeHeader(_ route: LocalDirectRoute) -> String {
        "JIKA-LOCAL/1 " + route.rawValue
    }

    static func declaredRoute(_ header: String) -> LocalDirectRoute? {
        [.hotspot, .sameNetwork].first { header == routeHeader($0) }
    }

    // Old peers send an offer as their first frame. The iPhone hotspot gateway
    // is recognizable on IPv4. Other peers on a tether can be LAN clients, so
    // require explicit agreement for other tether addresses and for IPv6.
    static func legacyRoute(initiator: String, receiver: String) -> LocalDirectRoute? {
        if initiator == "172.20.10.1" { return .hotspot }
        guard !initiator.contains(":"), !initiator.hasPrefix("172.20.10."), !receiver.hasPrefix("172.20.10.") else { return nil }
        return .sameNetwork
    }

    static func incomingRoute(requested: LocalDirectRoute?, addresses: HotspotICEAddresses,
                              onHotspot: Bool) -> LocalDirectRoute? {
        if let requested {
            // The IPv4 gateway owns the tether; other IPv4 peers on that interface are LAN clients.
            if onHotspot, !addresses.peer.contains(":"),
               (requested == .hotspot) != (addresses.peer == "172.20.10.1") { return nil }
            return requested
        }
        let route = legacyRoute(initiator: addresses.peer, receiver: addresses.local)
        if onHotspot && route != .hotspot { return nil }
        return route
    }

    private static func diagnosticError(_ error: Error) -> String {
        if let network = error as? NWError {
            switch network {
            case .posix(let code): return "posix:\(code.rawValue)"
            case .dns(let code): return "dns:\(code)"
            case .tls(let code): return "tls:\(code)"
            default: return "network"
            }
        }
        if error is CancellationError { return "cancelled" }
        if let url = error as? URLError { return "url:\(url.errorCode)" }
        return "code:\((error as NSError).code)"
    }

    /// Numeric addresses currently assigned to each active interface. The scope
    /// suffix of a link-local IPv6 address is implicit in its interface name.
    private static func assignedAddresses() -> [String: Set<String>] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [:] }
        defer { freeifaddrs(head) }
        var addresses = [String: Set<String>]()
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let node = cursor {
            let entry = node.pointee
            cursor = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, let name = entry.ifa_name, let addr = entry.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(addr.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer).prefix { $0 != "%" }
            addresses[String(cString: name), default: []].insert(String(ip))
        }
        return addresses
    }

    @MainActor
    final class Connection {
        private let socket: BrowserSocket
        private let outgoingRoute: LocalDirectRoute?
        fileprivate let interface: NWInterface
        private let permitted: @MainActor () async -> Bool
        fileprivate var eligibilityObservation: AnyCancellable?
        private static let maximumFrame = 192 * 1024

        fileprivate init(_ connection: NWConnection, on interface: NWInterface, outgoingRoute: LocalDirectRoute? = nil,
                         permitted: @escaping @MainActor () async -> Bool) {
            socket = BrowserSocket(connection)
            self.interface = interface
            self.outgoingRoute = outgoingRoute
            self.permitted = permitted
        }

        fileprivate func checkPermission() async throws {
            guard await permitted() else { throw URLError(.notConnectedToInternet) }
            try Task.checkCancellation()
        }

        func iceAddresses() throws -> HotspotICEAddresses {
            // A connection to a Bonjour service keeps its original service endpoint.
            // The ready TCP path supplies the two numeric endpoints actually in use.
            guard let path = socket.currentPath, path.status == .satisfied,
                  path.availableInterfaces.contains(where: { $0.index == interface.index }),
                  let local = numericAddress(path.localEndpoint), let peer = numericAddress(path.remoteEndpoint),
                  isAssignedToInterface(local), let addresses = HotspotICEAddresses(local: local, peer: peer)
            else { throw URLError(.cannotConnectToHost) }
            return addresses
        }

        private func numericAddress(_ endpoint: NWEndpoint?) -> String? {
            guard case let .hostPort(host, _) = endpoint,
                  host.interface == nil || host.interface?.index == interface.index else { return nil }
            let bytes: Data
            let family: Int32
            switch host {
            case .ipv4(let ip):
                bytes = ip.rawValue
                family = AF_INET
            case .ipv6(let ip):
                if let v4 = ip.asIPv4 {
                    bytes = v4.rawValue
                    family = AF_INET
                } else {
                    bytes = ip.rawValue
                    family = AF_INET6
                }
            default: return nil
            }
            // A zone identifies an interface on this device and cannot appear in
            // the SDP that goes to the peer. Its index was verified above.
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let success = bytes.withUnsafeBytes {
                inet_ntop(family, $0.baseAddress, &buffer, socklen_t(buffer.count)) != nil
            }
            return success ? String(cString: buffer) : nil
        }

        private func isAssignedToInterface(_ literal: String) -> Bool {
            if_nametoindex(interface.name) == UInt32(interface.index) &&
                assignedAddresses()[interface.name]?.contains(literal) == true
        }

        fileprivate func start(onWaiting: ((NWError) -> Void)? = nil) async throws {
            try await socket.start(onWaiting: onWaiting)
        }

        /// A four-byte, network-order length precedes each UTF-8 signaling token.
        fileprivate func write(_ token: String) async throws {
            let length = token.utf8.count
            guard (1...Self.maximumFrame).contains(length) else { throw URLError(.dataLengthExceedsMaximum) }
            var size = UInt32(length).bigEndian
            var frame = withUnsafeBytes(of: &size) { Data($0) }
            frame.append(contentsOf: token.utf8)
            try await socket.write(frame)
        }

        fileprivate func read() async throws -> String {
            let header = try await readExactly(4)
            let length = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maximumFrame).contains(length) else { throw URLError(.dataLengthExceedsMaximum) }
            let body = try await readExactly(length)
            guard let token = String(data: body, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
            return token
        }

        fileprivate func readExactly(_ length: Int) async throws -> Data {
            var data = Data()
            while data.count < length {
                guard let part = try await socket.read(maximum: min(length - data.count, BrowserSocket.chunk))
                else { throw URLError(.networkConnectionLost) }
                data.append(part)
            }
            return data
        }

        func exchange(_ offer: String, onOfferSent: @MainActor () -> Void) async throws -> String {
            defer { cancel() }
            guard let outgoingRoute else { throw URLError(.badServerResponse) }
            return try await withTimeout(.seconds(20)) {
                try await self.checkPermission()
                try await self.write(offer)
                onOfferSent()
                var response = try await self.read()
                if response == routeChallenge {
                    try await self.checkPermission()
                    try await self.write(routeHeader(outgoingRoute))
                    response = try await self.read()
                } else {
                    let addresses = try self.iceAddresses()
                    guard legacyRoute(initiator: addresses.local, receiver: addresses.peer) == outgoingRoute else {
                        throw URLError(.badServerResponse)
                    }
                }
                try await self.checkPermission()
                try await self.socket.write(Data([1]))
                return response
            }
        }

        fileprivate func withTimeout<T>(_ duration: Duration, operation: () async throws -> T) async throws -> T {
            var expired = false
            let timeout = Task {
                try await Task.sleep(for: duration)
                expired = true
                cancel()
            }
            defer { timeout.cancel() }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                do {
                    return try await operation()
                } catch {
                    if expired { throw URLError(.timedOut) }
                    throw error
                }
            } onCancel: {
                Task { @MainActor in self.cancel() }
            }
        }

        func cancel() {
            eligibilityObservation = nil
            socket.close()
        }
    }

    #if os(iOS)
    /// iOS does not publish a Personal Hotspot state API. Match the active, IP-bearing
    /// bridge interfaces at the time of each attempt, including IPv6-only bridges.
    private static func activeBridges() -> [(interface: NWInterface, hasIPv4: Bool)] {
        assignedAddresses().compactMap { name, ips in
            // NWInterface has no initializer from an index. Extract the interface
            // from a scoped literal, including on IPv4-only bridges, without sending a packet.
            guard name.hasPrefix("bridge"), let interface = IPv6Address("ff02::1%\(name)")?.interface,
                  interface.index > 0, UInt32(interface.index) == if_nametoindex(name) else { return nil }
            return (interface, ips.contains { !$0.contains(":") })
        }
    }

    static var hasActiveBridge: Bool { !activeBridges().isEmpty }
    #endif

    static func connect(to fingerprint: String, route: LocalDirectRoute = .hotspot) async throws -> Connection {
        let interfaces: [(NWInterface, NWProtocolIP.Options.Version)]
        switch route {
        case .hotspot:
            #if os(iOS)
            guard HotspotDirectConnectionPreference.isEnabled else { throw URLError(.notConnectedToInternet) }
            interfaces = activeBridges().map { ($0.interface, $0.hasIPv4 ? .v4 : .v6) }
            #else
            throw URLError(.notConnectedToInternet)
            #endif
        case .sameNetwork:
            let monitor = LANConnectionMonitor.shared
            await monitor.refresh()
            let assigned = assignedAddresses()
            interfaces = monitor.allowedInterfaces.compactMap { interface in
                guard let ips = assigned[interface.name] else { return nil }
                return (interface, ips.contains { !$0.contains(":") } ? .v4 : .v6)
            }
        }
        let connections = interfaces.map { interface, version in
            let endpoint = NWEndpoint.service(name: serviceName(for: fingerprint), type: serviceType,
                                              domain: domain, interface: interface)
            let parameters = NWParameters.tcp
            parameters.requiredInterface = interface
            // The Mac's advertised hotspot has an IPv4 gateway. Use its IPv4 address
            // whenever this bridge has one so WebRTC need not use link-local IPv6.
            let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options
            ip?.version = version
            let connection = Connection(NWConnection(to: endpoint, using: parameters), on: interface, outgoingRoute: route) {
                switch route {
                case .hotspot:
                    #if os(iOS)
                    return HotspotDirectConnectionPreference.isEnabled &&
                        activeBridges().contains { $0.interface.index == interface.index }
                    #else
                    return false
                    #endif
                case .sameNetwork:
                    return await LANConnectionMonitor.shared.permits(interface)
                }
            }
            if route == .sameNetwork {
                connection.eligibilityObservation = LANConnectionMonitor.shared.$allowedInterfaces.sink { [weak connection] allowed in
                    if !allowed.contains(where: { $0.index == interface.index }) { connection?.cancel() }
                }
            }
            return connection
        }
        let routeName = route == .hotspot ? "hotspot" : "sameNetwork"
        GuestDiagnostics.record("direct.lookup.started route=\(routeName) interfaces=\(connections.count)")
        guard !connections.isEmpty else { throw URLError(.notConnectedToInternet) }
        var winner: Connection?
        defer { for connection in connections where connection !== winner { connection.cancel() } }
        let started = ProcessInfo.processInfo.systemUptime
        let result = await withTaskGroup(of: Result<Connection, Error>.self) { group in
            for connection in connections {
                group.addTask { @MainActor in
                    let index = connection.interface.index
                    var stage = "permission"
                    do {
                        try await connection.checkPermission()
                        stage = "resolve-and-connect"
                        try await connection.withTimeout(.milliseconds(1500)) {
                            try await connection.start { error in
                                GuestDiagnostics.record("direct.lookup.waiting ifindex=\(index) error=\(diagnosticError(error))")
                            }
                        }
                        stage = "recheck-permission"
                        try await connection.checkPermission()
                        stage = "endpoints"
                        _ = try connection.iceAddresses()
                        return .success(connection)
                    } catch {
                        if !Task.isCancelled {
                            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                            GuestDiagnostics.record("direct.lookup.failed stage=\(stage) route=\(routeName) ifindex=\(index) error=\(diagnosticError(error)) elapsed_ms=\(ms)")
                        }
                        return .failure(error)
                    }
                }
            }
            var lastError: Error = URLError(.cannotFindHost)
            for await result in group {
                switch result {
                case .success:
                    group.cancelAll()
                    return result
                case .failure(let error):
                    lastError = error
                }
            }
            return .failure(lastError)
        }
        try Task.checkCancellation()
        let connected = try result.get()
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        GuestDiagnostics.record("direct.lookup.ready route=\(routeName) ifindex=\(connected.interface.index) elapsed_ms=\(ms)")
        winner = connected
        return connected
    }

    #if os(macOS)
    /// LANConnectionMonitor empties its allowed interfaces whenever the state of a
    /// Wi-Fi or wired Ethernet interface changes. Each time, the advertiser withdraws
    /// the Bonjour service and registers it again on the same interface. Record only
    /// changes in what is advertised, so repeated registrations cannot push connection
    /// events out of the debug log.
    struct AdvertisementLog {
        /// A registration on the same interface and route this soon after a
        /// withdrawal continues the earlier advertisement.
        static let continuity: TimeInterval = 30

        private struct Advertised {
            let route: LocalDirectRoute
            var withdrawn: Date?
            var repeats = 0
        }

        private var advertised = [Int: Advertised]()

        /// The event for a completed registration, or nil while the interface stays advertised.
        mutating func ready(ifindex: Int, route: LocalDirectRoute, at date: Date = .now) -> String? {
            if var current = advertised[ifindex], current.route == route,
               current.withdrawn.map({ date.timeIntervalSince($0) <= Self.continuity }) ?? true {
                current.withdrawn = nil
                current.repeats += 1
                advertised[ifindex] = current
                return nil
            }
            let event = "direct.advertisement.ready ifindex=\(ifindex) route=\(route.rawValue)" + repeats(on: ifindex)
            advertised[ifindex] = Advertised(route: route)
            return event
        }

        /// The registration went away. Another one may replace it shortly.
        mutating func withdrawn(ifindex: Int, at date: Date = .now) {
            if advertised[ifindex]?.withdrawn == nil { advertised[ifindex]?.withdrawn = date }
        }

        /// A failure ends the advertisement, so the next registration is recorded.
        /// Returns the fields to append to the failure event.
        mutating func failed(ifindex: Int) -> String {
            defer { advertised[ifindex] = nil }
            return repeats(on: ifindex)
        }

        /// Events for interfaces that were still advertised when the advertiser stopped.
        mutating func stopped(at date: Date = .now) -> [String] {
            defer { advertised.removeAll() }
            return advertised.keys.sorted().compactMap { ifindex in
                guard advertised[ifindex]?.withdrawn.map({ date.timeIntervalSince($0) <= Self.continuity }) ?? true
                else { return nil }
                return "direct.advertisement.stopped ifindex=\(ifindex)" + repeats(on: ifindex)
            }
        }

        /// Registrations left unrecorded since the last event for this interface.
        private func repeats(on ifindex: Int) -> String {
            guard let count = advertised[ifindex]?.repeats, count > 0 else { return "" }
            return " readvertised=\(count)"
        }
    }

    @MainActor
    final class Advertiser {
        private final class StoreObserver {
            weak var owner: Advertiser?
            init(_ owner: Advertiser) { self.owner = owner }
        }

        private static let serviceIPv4 = ["State:/Network/Service/.*/IPv4"] as CFArray
        private var store: SCDynamicStore?
        private var monitor: NWPathMonitor?
        /// Each socket and DNS-SD registration is bound to one permitted interface.
        private final class Binding {
            let interface: NWInterface
            let route: LocalDirectRoute
            var listener: NWListener?
            var service: DNSServiceRef?
            var retry: Task<Void, Never>?
            var retrySeconds = 2
            var onRegistration: ((DNSServiceErrorType) -> Void)?

            init(_ interface: NWInterface, route: LocalDirectRoute) {
                self.interface = interface
                self.route = route
            }

            func withdraw() {
                if let service { DNSServiceRefDeallocate(service); self.service = nil }
                listener?.cancel()
                listener = nil
            }
        }

        private var bindings = [Int: Binding]()
        private var allowedLAN = [NWInterface]()
        private var lanObservation: AnyCancellable?
        private var hotspotEnabled: () -> Bool = { false }
        private var fingerprint: String?
        private var answer: (@MainActor (String, HotspotICEAddresses, LocalDirectRoute) async throws -> String)?
        private var undelivered: (@MainActor (String) -> Void)?
        private var clients = [UUID: (Connection, Task<Void, Never>)]()
        private var advertisementLog = AdvertisementLog()

        func start(fingerprint: String, hotspotEnabled: @escaping () -> Bool,
                   onUndeliveredAnswer: @escaping @MainActor (String) -> Void = { _ in },
                   answer: @escaping @MainActor (String, HotspotICEAddresses, LocalDirectRoute) async throws -> String) {
            if self.fingerprint != fingerprint { stop() }
            self.answer = answer
            self.hotspotEnabled = hotspotEnabled
            undelivered = onUndeliveredAnswer
            if monitor != nil { reconcile(); return }
            self.fingerprint = fingerprint
            lanObservation = LANConnectionMonitor.shared.$allowedInterfaces.sink { [weak self] interfaces in
                self?.allowedLAN = interfaces
                self?.reconcile()
            }
            observeIPv4Services()
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                MainActor.assumeIsolated {
                    guard let self, let monitor, self.monitor === monitor else { return }
                    self.reconcile(hotspotPath: path)
                }
            }
            monitor.start(queue: .main)
        }

        private func observeIPv4Services() {
            // Dynamic Store notifications cover DHCP gateway changes even when
            // Network.framework still reports the same expensive Wi-Fi path.
            let observer = StoreObserver(self)
            defer { withExtendedLifetime(observer) {} }
            var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(observer).toOpaque(),
                retain: { info in
                    return UnsafeRawPointer(Unmanaged<StoreObserver>.fromOpaque(info).retain().toOpaque())
                }, release: { info in
                    Unmanaged<StoreObserver>.fromOpaque(info).release()
                }, copyDescription: nil)
            guard let store = SCDynamicStoreCreate(nil, "JIKA hotspot" as CFString, { store, _, info in
                guard let info else { return }
                let observer = Unmanaged<StoreObserver>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated {
                    guard let owner = observer.owner, owner.store === store, let monitor = owner.monitor else { return }
                    owner.reconcile(hotspotPath: monitor.currentPath)
                }
            }, &context) else { return }
            self.store = store
            if SCDynamicStoreSetNotificationKeys(store, nil, Self.serviceIPv4) {
                SCDynamicStoreSetDispatchQueue(store, .main)
            }
        }

        private func reconcile(hotspotPath: NWPath? = nil) {
            var desired = [Int: (NWInterface, LocalDirectRoute)]()
            for interface in allowedLAN { desired[interface.index] = (interface, .sameNetwork) }
            if hotspotEnabled(), let path = hotspotPath ?? monitor?.currentPath, let wifi = hotspotWiFi(on: path) {
                desired[wifi.index] = (wifi, .hotspot)
            }
            for (index, binding) in bindings where desired[index]?.1 != binding.route ||
                    desired[index]?.0.name != binding.interface.name {
                retire(binding)
                bindings[index] = nil
            }
            for (index, entry) in desired where bindings[index] == nil {
                bindings[index] = Binding(entry.0, route: entry.1)
            }
            startPendingListeners()
        }

        private func permits(_ binding: Binding, route: LocalDirectRoute? = nil) async -> Bool {
            let index = binding.interface.index
            guard bindings[index] === binding else { return false }
            switch route ?? binding.route {
            case .hotspot:
                guard hotspotEnabled(), let path = monitor?.currentPath else { return false }
                return hotspotWiFi(on: path)?.index == index
            case .sameNetwork:
                let allowed = await LANConnectionMonitor.shared.permits(binding.interface)
                return allowed && bindings[index] === binding
            }
        }

        private func isHotspotInterface(_ binding: Binding) -> Bool {
            guard let path = monitor?.currentPath else { return false }
            return hotspotWiFi(on: path)?.index == binding.interface.index
        }

        private func hotspotWiFi(on path: NWPath) -> NWInterface? {
            let wifi = path.availableInterfaces.filter { $0.type == .wifi }
            // Personal Hotspot can list en0 more than once on the same path.
            guard path.status == .satisfied, path.isExpensive, let interface = wifi.first,
                  wifi.allSatisfy({ $0.index == interface.index }),
                  let store, let services = SCDynamicStoreCopyMultiple(store, nil, Self.serviceIPv4) as? [String: [String: Any]]
            else { return nil }
            let matches = services.values.contains { state in
                state[kSCPropInterfaceName as String] as? String == interface.name &&
                state[kSCPropNetIPv4Router as String] as? String == "172.20.10.1"
            }
            return matches ? interface : nil
        }

        private func startPendingListeners() {
            guard fingerprint != nil else { return }
            let pending = bindings.values.filter { $0.listener == nil && $0.retry == nil }
            // When Wi-Fi and Ethernet reach the same LAN, their SRV records must
            // agree on the port. Let one listener choose it and reuse it on the others.
            if let port = bindings.values.compactMap({ $0.listener?.port }).first {
                for binding in pending { listen(binding, port: port) }
            } else if !bindings.values.contains(where: { $0.listener != nil }), let first = pending.first {
                listen(first, port: .any)
            }
        }

        private func listen(_ binding: Binding, port: NWEndpoint.Port) {
            let parameters = NWParameters.tcp
            parameters.requiredInterface = binding.interface
            parameters.acceptLocalOnly = true
            parameters.allowLocalEndpointReuse = true
            do {
                let listener = try NWListener(using: parameters, on: port)
                binding.listener = listener
                listener.newConnectionHandler = { [weak self, weak binding, weak listener] connection in
                    MainActor.assumeIsolated {
                        guard let self, let binding, let listener, binding.listener === listener else { connection.cancel(); return }
                        self.accept(connection, on: binding)
                    }
                }
                listener.stateUpdateHandler = { [weak self, weak binding, weak listener] state in
                    MainActor.assumeIsolated {
                        guard let self, let binding, let listener, binding.listener === listener else { return }
                        switch state {
                        case .ready:
                            Task {
                                let allowed = await self.permits(binding)
                                guard binding.listener === listener else { return }
                                if allowed, let port = listener.port, self.advertise(binding, port: port) {
                                    self.startPendingListeners()
                                } else {
                                    self.retry(binding)
                                }
                            }
                        case .failed(let error):
                            let index = binding.interface.index
                            GuestDiagnostics.record("direct.listener.failed ifindex=\(index) error=\(diagnosticError(error))"
                                + self.advertisementLog.failed(ifindex: index))
                            self.retry(binding)
                        default: break
                        }
                    }
                }
                listener.start(queue: .main)
            } catch {
                let index = binding.interface.index
                GuestDiagnostics.record("direct.listener.failed ifindex=\(index) error=\(diagnosticError(error))"
                    + advertisementLog.failed(ifindex: index))
                retry(binding)
            }
        }

        private func advertise(_ binding: Binding, port: NWEndpoint.Port) -> Bool {
            guard let fingerprint, let index = UInt32(exactly: binding.interface.index), index != 0 else { return false }
            binding.onRegistration = { [weak self, weak binding] error in
                if let self, let binding { self.registered(binding, error: error) }
            }
            // Supply the DNS-SD interface index explicitly. In particular, never
            // use index zero, which publishes the service on all interfaces.
            let status = DNSServiceRegister(&binding.service, DNSServiceFlags(kDNSServiceFlagsNoAutoRename), index,
                serviceName(for: fingerprint), serviceType, domain, nil, port.rawValue.bigEndian, 0, nil,
                { _, _, error, _, _, _, context in
                    guard let context else { return }
                    let binding = Unmanaged<Binding>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated { binding.onRegistration?(error) }
                }, Unmanaged.passUnretained(binding).toOpaque())
            guard status == kDNSServiceErr_NoError, let service = binding.service else {
                GuestDiagnostics.record("direct.advertisement.failed ifindex=\(index) error=dns:\(status)"
                    + advertisementLog.failed(ifindex: binding.interface.index))
                return false
            }
            return DNSServiceSetDispatchQueue(service, .main) == kDNSServiceErr_NoError
        }

        private func registered(_ binding: Binding, error: DNSServiceErrorType) {
            let index = binding.interface.index
            if error == kDNSServiceErr_NoError {
                binding.retrySeconds = 2
                if let event = advertisementLog.ready(ifindex: index, route: binding.route) {
                    GuestDiagnostics.record(event)
                }
            } else {
                GuestDiagnostics.record("direct.advertisement.failed ifindex=\(index) error=dns:\(error)"
                    + advertisementLog.failed(ifindex: index))
                retry(binding)
            }
        }

        private func retry(_ binding: Binding) {
            binding.withdraw()
            guard bindings[binding.interface.index] === binding else { return }
            advertisementLog.withdrawn(ifindex: binding.interface.index)
            guard binding.retry == nil else { return }
            let delay = binding.retrySeconds
            binding.retrySeconds = min(60, delay * 2)
            binding.retry = Task { [weak self, weak binding] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                binding?.retry = nil
                self?.reconcile()
            }
            startPendingListeners()
        }

        private func accept(_ nw: NWConnection, on binding: Binding) {
            guard clients.count < 8, let answer else { nw.cancel(); return }
            let id = UUID()
            var selectedRoute: LocalDirectRoute?
            let connection = Connection(nw, on: binding.interface) { [weak self, weak binding] in
                guard let self, let binding else { return false }
                return await self.permits(binding, route: selectedRoute)
            }
            let onUndelivered = undelivered
            let task = Task { [weak self] in
                var stage = "receive-offer"
                defer {
                    connection.cancel()
                    self?.clients.removeValue(forKey: id)
                }
                do {
                    let (offer, addresses, route) = try await connection.withTimeout(.seconds(20)) {
                        try await connection.checkPermission()
                        try await connection.start()
                        let offer = try await connection.read()
                        let addresses = try connection.iceAddresses()
                        guard let self else { throw CancellationError() }
                        let onHotspot = self.isHotspotInterface(binding)
                        let route: LocalDirectRoute
                        if let inferred = incomingRoute(requested: nil, addresses: addresses, onHotspot: onHotspot) {
                            route = inferred
                        } else {
                            try await connection.write(routeChallenge)
                            guard let requested = declaredRoute(try await connection.read()),
                                  let approved = incomingRoute(requested: requested, addresses: addresses, onHotspot: onHotspot)
                            else { throw URLError(.badServerResponse) }
                            route = approved
                        }
                        selectedRoute = route
                        try await connection.checkPermission()
                        return (offer, addresses, route)
                    }
                    try Task.checkCancellation()
                    GuestDiagnostics.record("direct.incoming.offer ifindex=\(binding.interface.index)")
                    var notified = false
                    let discard: @MainActor () -> Void = {
                        if !notified {
                            notified = true
                            onUndelivered?(offer)
                        }
                    }
                    // Preparing an answer uses asynchronous WebRTC work. If it
                    // stalls, retire that pending session and free the client slot.
                    let deadline = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(20)) } catch { return }
                        guard let (_, task) = self?.clients.removeValue(forKey: id) else { return }
                        task.cancel()
                        connection.cancel()
                        discard()
                    }
                    defer { deadline.cancel() }
                    try await connection.checkPermission()
                    stage = "prepare-answer"
                    let response = try await answer(offer, addresses, route)
                    guard !Task.isCancelled else { discard(); return }
                    deadline.cancel()
                    do {
                        stage = "send-answer"
                        try await connection.withTimeout(.seconds(3)) {
                            try await connection.checkPermission()
                            try await connection.write(response)
                            GuestDiagnostics.record("direct.incoming.answer ifindex=\(binding.interface.index)")
                            stage = "acknowledge-answer"
                            guard try await connection.readExactly(1) == Data([1]) else { throw URLError(.badServerResponse) }
                        }
                    } catch {
                        GuestDiagnostics.record("direct.incoming.failed stage=\(stage) error=\(diagnosticError(error))")
                        discard()
                    }
                } catch {
                    // Invalid, truncated, or unauthenticated offers never receive a response.
                    GuestDiagnostics.record("direct.incoming.failed stage=\(stage) error=\(diagnosticError(error))")
                }
            }
            clients[id] = (connection, task)
        }

        private func retire(_ binding: Binding) {
            binding.retry?.cancel()
            binding.withdraw()
            advertisementLog.withdrawn(ifindex: binding.interface.index)
            for (id, client) in clients where client.0.interface.index == binding.interface.index {
                client.1.cancel()
                client.0.cancel()
                clients[id] = nil
            }
        }

        private func stopMonitoring() {
            monitor?.cancel()
            monitor = nil
            if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
            store = nil
        }

        func stop() {
            stopMonitoring()
            lanObservation = nil
            for binding in bindings.values { retire(binding) }
            bindings.removeAll()
            for event in advertisementLog.stopped() { GuestDiagnostics.record(event) }
            allowedLAN.removeAll()
            fingerprint = nil
            answer = nil
            undelivered = nil
        }
    }
    #endif
}
