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

    struct Endpoint: Equatable {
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

    private static let cookie: [UInt8] = [0x21, 0x12, 0xa4, 0x42]

    /// RFC 8489 Binding Success Response with exactly one XOR-MAPPED-ADDRESS.
    static func mapping(_ packet: [UInt8], transaction: [UInt8]) -> Endpoint? {
        guard transaction.count == 12, packet.count >= 32, packet.count.isMultiple(of: 4),
              packet.prefix(2).elementsEqual([1, 1]), packet[4..<8].elementsEqual(cookie),
              packet[8..<20].elementsEqual(transaction), read16(packet, 2) == packet.count - 20 else { return nil }
        var position = 20
        var endpoint: Endpoint?
        while position < packet.count {
            let type = read16(packet, position)
            let count = read16(packet, position + 2)
            let value = position + 4
            position = value + ((count + 3) & ~3)
            guard position <= packet.count else { return nil }
            if type == 0x0020 {
                guard endpoint == nil, count == 8, packet[value + 1] == 1 else { return nil }
                let port = UInt16(read16(packet, value + 2)) ^ 0x2112
                let ip = (0..<4).map { String(packet[value + 4 + $0] ^ cookie[$0]) }.joined(separator: ".")
                guard port > 0, LANInterfaceAddresses.globalIP(ip) == ip else { return nil }
                endpoint = Endpoint(ip: ip, port: port)
            }
        }
        return endpoint
    }

    private static func read16(_ packet: [UInt8], _ offset: Int) -> Int {
        Int(packet[offset]) << 8 | Int(packet[offset + 1])
    }

    final class Worker: @unchecked Sendable {
        // Network and resolver state live on a single background queue. Only cancellation crosses queues.
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        private var stopped: Bool { lock.withLock { cancelled } }
        private let deadline = ProcessInfo.processInfo.systemUptime + 2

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

        func probe(source: String, interface: UInt32, primary: Endpoint, secondary: Endpoint) -> String? {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var index = interface
            var address = Endpoint(ip: source, port: 0).socketAddress
            let bound = withUnsafeBytes(of: &address) {
                bind(fd, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t($0.count))
            }
            guard bound == 0, index > 0,
                  setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else { return nil }
            return STUNPortObservation.compare(primary: primary, secondary: secondary) { destination in
                binding(fd, destination: destination)
            }
        }

        private func binding(_ fd: Int32, destination: Endpoint) -> Endpoint? {
            guard !stopped, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let transaction = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
            let request = [0, 1, 0, 0] + cookie + transaction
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

        private func readable(_ fd: Int32, until end: TimeInterval) -> Bool {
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
            var endpoint: String?
            var finished = false
        }

        private func resolve(_ name: String, port: UInt16) -> Endpoint? {
            guard !stopped else { return nil }
            let result = DNSAnswer()
            var service: DNSServiceRef?
            let error = DNSServiceGetAddrInfo(&service, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4), name,
                                              { _, flags, _, error, _, address, _, context in
                guard let context else { return }
                let result = Unmanaged<DNSAnswer>.fromOpaque(context).takeUnretainedValue()
                if error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
                   let address, Int32(address.pointee.sa_family) == AF_INET {
                    let v4 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    let ip = withUnsafeBytes(of: v4) { $0.map(String.init).joined(separator: ".") }
                    if LANInterfaceAddresses.globalIP(ip) == ip { result.endpoint = ip }
                }
                result.finished = result.endpoint != nil || flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0
            }, Unmanaged.passUnretained(result).toOpaque())
            guard error == kDNSServiceErr_NoError, let service else { return nil }
            defer { DNSServiceRefDeallocate(service) }
            while !result.finished {
                guard readable(DNSServiceRefSockFD(service), until: deadline),
                      DNSServiceProcessResult(service) == kDNSServiceErr_NoError else { return nil }
            }
            return result.endpoint.map { Endpoint(ip: $0, port: port) }
        }

        private static func interfaceIndex(for source: String) -> UInt32? {
            var head: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&head) == 0, let head else { return nil }
            defer { freeifaddrs(head) }
            let target = inet_addr(source)
            var indices = Set<UInt32>()
            var cursor: UnsafeMutablePointer<ifaddrs>? = head
            while let entry = cursor {
                cursor = entry.pointee.ifa_next
                guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                      entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                      UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr == target
                else { continue }
                indices.insert(if_nametoindex(entry.pointee.ifa_name))
            }
            return indices.count == 1 ? indices.first : nil
        }
    }
}
