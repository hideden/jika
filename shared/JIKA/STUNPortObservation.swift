import Darwin
import dnssd
import Foundation

/// A best-effort IPv4 observation on a separate socket. Only the public address
/// of a reproducible port difference leaves this probe; the ports are not ICE candidates.
enum STUNPortObservation {
    static let primaryURL = "stun:stun.cloudflare.com:3478"
    // Concurrent invites may probe independently. Skip excess work instead of queueing stale DNS requests.
    private static let slots = DispatchSemaphore(value: 2)
    private static func claimSlot() -> Bool { slots.wait(timeout: .now()) == .success }

    struct Endpoint: Equatable, Sendable {
        let ip: String
        let port: UInt16

        var socketAddress: sockaddr_in {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr(ip)
            return address
        }
    }

    static func differingPortsAddress() async -> String? {
        guard !Task.isCancelled, claimSlot() else { return nil }
        defer { slots.signal() }
        let worker = Worker()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: worker.run())
                }
            }
        } onCancel: { worker.cancel() }
    }

    static func compare(primary: Endpoint, secondary: Endpoint, binding: (Endpoint) -> Endpoint?) -> String? {
        guard let first = binding(primary), let second = binding(secondary),
              first.ip == second.ip, first.port != second.port,
              binding(primary) == first, binding(secondary) == second else { return nil }
        return first.ip
    }

    static func mapping(_ packet: [UInt8], transaction: [UInt8]) -> Endpoint? {
        // Ordinary ICE observations have always ignored optional behavior
        // attributes. Only the manual diagnostic interprets those fields.
        guard let mapped = STUNBinding.parse(packet, transaction: transaction, includeBehavior: false)?.mapped,
              !mapped.ip.contains(":") else { return nil }
        return mapped
    }

    final class Worker: @unchecked Sendable {
        // Network and resolver state live on a single background queue. Only cancellation crosses queues.
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var stopped: Bool { lock.withLock { cancelled } }
        let deadline: TimeInterval

        init(timeout: TimeInterval = 2) {
            deadline = ProcessInfo.processInfo.systemUptime + timeout
        }

        func run() -> String? {
            guard !stopped, let cloudflare = resolve("stun.cloudflare.com.", port: 3478),
                  let google = resolve("stun.l.google.com.", port: 19302), cloudflare.ip != google.ip,
                  let source = LANInterfaceAddresses.routeSource(to: cloudflare.ip, port: cloudflare.port),
                  LANInterfaceAddresses.routeSource(to: google.ip, port: google.port) == source,
                  let index = Self.interfaceIndex(for: source) else { return nil }

            let observation = probe(source: source, interface: index, primary: cloudflare, secondary: google)
            guard observation != nil, !stopped, Self.interfaceIndex(for: source) == index,
                  LANInterfaceAddresses.routeSource(to: cloudflare.ip, port: cloudflare.port) == source,
                  LANInterfaceAddresses.routeSource(to: google.ip, port: google.port) == source else { return nil }
            return observation
        }

        /// Bind to the selected interface without connecting. A diagnostic can
        /// then check replies from a server address it has not sent to yet.
        static func boundSocket(source: String, interface: UInt32) -> Int32? {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return nil }
            var index = interface
            var address = Endpoint(ip: source, port: 0).socketAddress
            let bound = withUnsafeBytes(of: &address) {
                bind(fd, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t($0.count))
            }
            guard bound == 0, index > 0,
                  setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                close(fd)
                return nil
            }
            return fd
        }

        func probe(source: String, interface: UInt32, primary: Endpoint, secondary: Endpoint) -> String? {
            guard let fd = Self.boundSocket(source: source, interface: interface) else { return nil }
            defer { close(fd) }
            return STUNPortObservation.compare(primary: primary, secondary: secondary) { destination in
                binding(fd, destination: destination)
            }
        }

        private func binding(_ fd: Int32, destination: Endpoint) -> Endpoint? {
            guard !stopped, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let transaction = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
            let request = STUNBinding.request(transaction: transaction, change: .none)
            let peer = destination.socketAddress
            let sent = withUnsafeBytes(of: peer) { address in
                request.withUnsafeBytes { payload in
                    sendto(fd, payload.baseAddress, payload.count, MSG_DONTWAIT,
                           address.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count))
                }
            }
            guard sent == request.count else { return nil }
            let end = min(deadline, ProcessInfo.processInfo.systemUptime + 0.6)
            var buffer = [UInt8](repeating: 0, count: 2049)
            while readable(fd, until: end) {
                var sender = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let size = withUnsafeMutableBytes(of: &sender) { address in
                    buffer.withUnsafeMutableBytes { data in
                        recvfrom(fd, data.baseAddress, data.count, MSG_DONTWAIT,
                                 address.baseAddress!.assumingMemoryBound(to: sockaddr.self), &length)
                    }
                }
                guard size >= 0 else { return nil }
                guard size < buffer.count, sender.sin_family == peer.sin_family, sender.sin_port == peer.sin_port,
                      sender.sin_addr.s_addr == peer.sin_addr.s_addr else { continue }
                if let mapped = STUNPortObservation.mapping(Array(buffer.prefix(size)), transaction: transaction) { return mapped }
            }
            return nil
        }

        func readable(_ fd: Int32, until end: TimeInterval) -> Bool {
            while !stopped {
                let remaining = end - ProcessInfo.processInfo.systemUptime
                guard remaining > 0, fd >= 0 else { return false }
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let status = poll(&p, 1, Int32(min(50, ceil(remaining * 1000))))
                if status > 0 { return p.revents & Int16(POLLIN) != 0 }
                if status < 0 && errno != EINTR { return false }
            }
            return false
        }

        private final class DNSAnswer {
            let family: Int32
            init(family: Int32) { self.family = family }
            var endpoint: String?
            var finished = false
        }

        func resolve(_ name: String, port: UInt16, family: Int32 = AF_INET, until end: TimeInterval? = nil) -> Endpoint? {
            guard !stopped else { return nil }
            let result = DNSAnswer(family: family)
            var service: DNSServiceRef?
            let proto = family == AF_INET6 ? kDNSServiceProtocol_IPv6 : kDNSServiceProtocol_IPv4
            let error = DNSServiceGetAddrInfo(&service, 0, 0, DNSServiceProtocol(proto), name,
                                              { _, flags, _, error, _, address, _, context in
                guard let context else { return }
                let result = Unmanaged<DNSAnswer>.fromOpaque(context).takeUnretainedValue()
                if error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                   let address, Int32(address.pointee.sa_family) == result.family {
                    var host = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        result.endpoint = LANInterfaceAddresses.globalIP(String(cString: host))
                    }
                }
                result.finished = result.endpoint != nil || flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0
            }, Unmanaged.passUnretained(result).toOpaque())
            guard error == kDNSServiceErr_NoError, let service else { return nil }
            defer { DNSServiceRefDeallocate(service) }
            while !result.finished {
                guard readable(DNSServiceRefSockFD(service), until: min(end ?? deadline, deadline)),
                      DNSServiceProcessResult(service) == kDNSServiceErr_NoError else { return nil }
            }
            return result.endpoint.map { Endpoint(ip: $0, port: port) }
        }

        static func interfaceIndex(for source: String) -> UInt32? {
            var head: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&head) == 0, let head else { return nil }
            defer { freeifaddrs(head) }
            let ipv6 = source.contains(":")
            let family = ipv6 ? AF_INET6 : AF_INET
            var target = in6_addr()
            guard inet_pton(family, source, &target) == 1 else { return nil }
            var indices = Set<UInt32>()
            var cursor: UnsafeMutablePointer<ifaddrs>? = head
            while let entry = cursor {
                cursor = entry.pointee.ifa_next
                guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == family,
                      entry.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
                let ptr = UnsafeRawPointer(address)
                if ipv6 {
                    var local = ptr.assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                    guard memcmp(&target, &local, MemoryLayout<in6_addr>.size) == 0 else { continue }
                } else {
                    var local = ptr.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    guard memcmp(&target, &local, MemoryLayout<in_addr>.size) == 0 else { continue }
                }
                let index = if_nametoindex(entry.pointee.ifa_name)
                if index > 0 { indices.insert(index) }
            }
            return indices.count == 1 ? indices.first : nil
        }
    }
}
