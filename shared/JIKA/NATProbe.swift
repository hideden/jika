import Darwin
import Foundation

/// Short, user-initiated tests only. No candidate, raw IP or port from this
/// worker is added to an offer, saved in preferences, or logged.
enum NATProbe {
    typealias Progress = @Sendable (NATDiagnosis.Stage) -> Void
    typealias Endpoint = STUNBinding.Endpoint
    private static let behaviorHost = "stunserver2025.stunprotocol.org."
    private static let ordinaryHost = "stun.cloudflare.com."
    private static let secondaryHost = "stun.l.google.com."

    static func run(includeGateway: Bool, progress: @escaping Progress) async -> NATDiagnosis {
        let worker = STUNPortObservation.Worker(timeout: 15)
        return await withTaskCancellationHandler {
            let (measurement, path) = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let test = Session(worker: worker)
                    let result = test.measure(progress: progress)
                    continuation.resume(returning: (result, test.path))
                }
            }
            var result = measurement
            guard !worker.stopped, !result.routeChanged, includeGateway, let path else { return result }
            progress(.gateway)
            if let route = await GatewayLANRoute.current(toward: path.peer.ip),
               route.localAddress == path.source, !worker.stopped {
                result.gateway = await NATGatewayCheck.measure(route: route, external: path.external, worker: worker)
            }
            return path.isCurrent ? result : NATDiagnosis(routeChanged: true)
        } onCancel: { worker.cancel() }
    }

    fileprivate struct Path: Sendable {
        let source: String
        let interface: UInt32
        let peer: Endpoint
        let external: String

        var isCurrent: Bool {
            LANInterfaceAddresses.routeSource(to: peer.ip, port: peer.port) == source &&
                STUNPortObservation.Worker.interfaceIndex(for: source) == interface
        }
    }

    /// Owned by one utility queue. Only Worker.cancel() crosses threads.
    final class Session {
        private let worker: STUNPortObservation.Worker
        private var source: String?
        fileprivate private(set) var path: Path?
        private var nextSend: TimeInterval = 0
        private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
        private var stopped: Bool { worker.stopped || now >= worker.deadline }

        init(worker: STUNPortObservation.Worker) { self.worker = worker }

        func measure(progress: Progress) -> NATDiagnosis {
            var diagnosis = NATDiagnosis()
            progress(.ipv4)
            if let test = ipv4(host: behaviorHost, progress: progress) ?? ipv4(host: ordinaryHost, progress: progress) {
                diagnosis.ipv4 = true
                diagnosis.mapping = test.mapping
                diagnosis.filtering = test.filtering
            }
            progress(.ipv6)
            diagnosis.ipv6 = ipv6()
            return path?.isCurrent == false ? NATDiagnosis(routeChanged: true) : diagnosis
        }

        private func ipv4(host: String, progress: Progress) -> STUNBehaviorTest.Result? {
            guard !stopped, let endpoint = worker.resolve(host, port: 3478, until: now + 1.6),
                  let local = LANInterfaceAddresses.routeSource(to: endpoint.ip, port: endpoint.port),
                  let interface = STUNPortObservation.Worker.interfaceIndex(for: local),
                  let mapping = STUNPortObservation.Worker.boundSocket(source: local, interface: interface) else { return nil }
            defer { close(mapping) }
            // Keep both sockets open to exclude accidental source port reuse.
            guard let filtering = STUNPortObservation.Worker.boundSocket(source: local, interface: interface) else { return nil }
            defer { close(filtering) }
            source = local
            let reading = STUNBehaviorTest.measure(primary: endpoint, otherServer: {
                // No OTHER-ADDRESS. Ordinary STUN servers can confirm a
                // difference but cannot separate ADM from APDM or test filtering.
                host == ordinaryHost ? worker.resolve(secondaryHost, port: 19302, until: now + 1.4)
                                     : worker.resolve(ordinaryHost, port: 3478, until: now + 1.4)
            }, mapping: { self.exchange(mapping, to: $0, from: $1, change: $2) },
               filtering: { self.exchange(filtering, to: $0, from: $1, change: $2) }, progress: progress)
            if let reading {
                path = Path(source: local, interface: interface, peer: endpoint, external: reading.publicAddress)
            }
            return reading
        }

        /// A positive result requires a real UDP round-trip with a global IPv6
        /// mapping. Merely having a local IPv6 address does not establish this.
        private func ipv6() -> Bool {
            guard !stopped,
                  LANInterfaceAddresses.current().onDevice.contains(where: { $0.contains(":") && !$0.hasPrefix("fe80:") }),
                  let endpoint = worker.resolve(ordinaryHost, port: 3478, family: AF_INET6, until: now + 1.5),
                  let local = LANInterfaceAddresses.routeSource(to: endpoint.ip, port: endpoint.port),
                  var interface = STUNPortObservation.Worker.interfaceIndex(for: local),
                  path == nil || path?.interface == interface else { return false }
            var target = sockaddr_in6()
            target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = endpoint.port.bigEndian
            guard inet_pton(AF_INET6, endpoint.ip, &target.sin6_addr) == 1 else { return false }
            let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            // Do not report dual stack for a Wi-Fi test when only cellular
            // data provides a route to the IPv6 service.
            guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &interface,
                             socklen_t(MemoryLayout<UInt32>.size)) == 0 else { return false }
            let connected = withUnsafeBytes(of: target) {
                connect(fd, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t($0.count))
            }
            guard connected == 0 else { return false }
            let transaction = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
            let request = STUNBinding.request(transaction: transaction, change: .none)
            for _ in 0..<2 {
                guard !stopped, request.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }) == request.count
                else { return false }
                let end = min(now + 0.75, worker.deadline)
                var bytes = [UInt8](repeating: 0, count: 2049)
                while worker.readable(fd, until: end) {
                    let size = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
                    guard size > 0 else { return false }
                    if let reply = STUNBinding.parse(Array(bytes.prefix(size)), transaction: transaction),
                       reply.mapped.ip.contains(":"), reply.origin == nil || reply.origin == endpoint {
                        return LANInterfaceAddresses.routeSource(to: endpoint.ip, port: endpoint.port) == local
                    }
                }
            }
            return false
        }

        private func exchange(_ fd: Int32, to destination: Endpoint, from expected: Endpoint,
                              change: STUNBinding.Change) -> STUNBehaviorTest.Reply {
            guard !stopped, let source,
                  LANInterfaceAddresses.routeSource(to: destination.ip, port: destination.port) == source else { return .invalid }
            return performBinding(fd, to: destination, from: expected, change: change)
        }

        /// Operate on an already-bound socket. Separate the wire exchange
        /// from route selection so tests can exercise it entirely on loopback.
        func performBinding(_ fd: Int32, to destination: Endpoint, from expected: Endpoint,
                            change: STUNBinding.Change, timeouts: [TimeInterval] = [0.65, 1.05]) -> STUNBehaviorTest.Reply {
            guard !stopped else { return .invalid }
            let transaction = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
            let request = STUNBinding.request(transaction: transaction, change: change)
            let target = destination.socketAddress
            // Space out transactions even on a low-latency network (RFC 5780 §5).
            if nextSend > now { Thread.sleep(forTimeInterval: min(0.11, max(0, nextSend - now))) }
            nextSend = now + 0.11
            for timeout in timeouts {
                guard !stopped else { return .invalid }
                let count = withUnsafeBytes(of: target) { address in
                    request.withUnsafeBytes {
                        sendto(fd, $0.baseAddress, $0.count, MSG_DONTWAIT,
                               address.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count))
                    }
                }
                guard count == request.count else { return .invalid }
                let end = min(now + timeout, worker.deadline)
                var bytes = [UInt8](repeating: 0, count: 2049)
                while worker.readable(fd, until: end) {
                    var sender = sockaddr_in()
                    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = withUnsafeMutableBytes(of: &sender) { from in
                        bytes.withUnsafeMutableBytes {
                            recvfrom(fd, $0.baseAddress, $0.count, MSG_DONTWAIT,
                                     from.baseAddress!.assumingMemoryBound(to: sockaddr.self), &length)
                        }
                    }
                    guard n >= 0 else { return .invalid }
                    guard n >= 20, bytes[8..<20].elementsEqual(transaction) else { continue }
                    // An error reply or a server ignoring CHANGE is not a timeout.
                    guard length == MemoryLayout<sockaddr_in>.size, Int32(sender.sin_family) == AF_INET,
                          sender.sin_addr.s_addr == inet_addr(expected.ip), sender.sin_port == expected.port.bigEndian,
                          let reply = STUNBinding.parse(Array(bytes.prefix(n)), transaction: transaction),
                          !reply.mapped.ip.contains(":"), reply.origin == nil || reply.origin == expected else { return .invalid }
                    return .binding(reply)
                }
                guard !stopped, now >= end else { return .invalid }
            }
            return .timeout
        }
    }
}
