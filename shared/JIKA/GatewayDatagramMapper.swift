import Darwin
import Foundation
import os

/// IPv4 PCP MAP (RFC 6887) and NAT-PMP (RFC 6886). The caller supplies the
/// gateway for the interface on which it has verified the WebRTC UDP socket.
enum GatewayDatagramMapper {
    static func attempt(gateway: String, localAddress: String, internalPort: UInt16,
                     suggestedExternalPort: UInt16, suggestedExternalAddress: String? = nil,
                     lifetime: UInt32) async -> GatewayMappingAttempt {
        guard let peer = socketAddress(gateway, port: 5351),
              let source = socketAddress(localAddress, port: 0) else { return .unavailable }
        return await attempt(localAddress: localAddress, internalPort: internalPort,
                          suggestedExternalPort: suggestedExternalPort, suggestedExternalAddress: suggestedExternalAddress,
                          lifetime: lifetime) { request, waits in
            guard localAddress != gateway, LANInterfaceAddresses.current().sharesLAN(local: localAddress, peer: gateway),
                  LANInterfaceAddresses.routeSource(to: gateway, port: 5351) == localAddress else { return nil }
            return exchange(request, from: source, to: peer, waits: waits)
        }
    }

    typealias Exchange = @Sendable (_ request: [UInt8], _ waitMilliseconds: [Int32]) -> [UInt8]?

    /// The diagnostic never constructs a lease request. Keep its only two
    /// allowed operations separate even from the negotiation fallback code.
    static func queryStatus(_ route: GatewayLANRoute, external: String,
                            mayContinue: @Sendable () -> Bool) -> NATDiagnosis.Gateway {
        guard let source = socketAddress(route.localAddress, port: 0),
              let peer = socketAddress(route.gateway, port: 5351) else { return .init() }
        return queryStatus(localAddress: route.localAddress, external: external) { request, waits in
            guard mayContinue(), route.localAddress != route.gateway,
                  LANInterfaceAddresses.current().sharesLAN(local: route.localAddress, peer: route.gateway),
                  LANInterfaceAddresses.routeSource(to: route.gateway, port: 5351) == route.localAddress else { return nil }
            return exchange(request, from: source, to: peer, waits: waits)
        }
    }

    static func queryStatus(localAddress: String, external: String, exchange: Exchange) -> NATDiagnosis.Gateway {
        var result = NATDiagnosis.Gateway()
        guard let source = socketAddress(localAddress, port: 0) else { return result }
        var announce = [UInt8](repeating: 0, count: 24)
        announce[0] = 2
        announce[18] = 255
        announce[19] = 255
        announce.replaceSubrange(20..<24, with: withUnsafeBytes(of: source.sin_addr) { Array($0) })
        if let reply = exchange(announce, [450]), reply.count >= 24, reply.count.isMultiple(of: 4),
           reply.prefix(8).elementsEqual([2, 128, 0, 0, 0, 0, 0, 0]) { result.pcp = true }
        if let reply = exchange([0, 0], [400]), reply.count == 12, reply.prefix(4).elementsEqual([0, 128, 0, 0]) {
            let ip = reply.suffix(4).map { String($0) }.joined(separator: ".")
            if let ip = LANInterfaceAddresses.canonicalIP(ip) {
                result.natPMP = true
                result.differentWAN = ip != external
            }
        }
        return result
    }

    // The datagram exchange is injectable for testing negotiation and lease cleanup.
    static func attempt(localAddress: String, internalPort: UInt16, suggestedExternalPort: UInt16,
                     suggestedExternalAddress: String? = nil, lifetime: UInt32,
                     exchange: @escaping Exchange) async -> GatewayMappingAttempt {
        guard !Task.isCancelled, internalPort >= 1024, suggestedExternalPort > 0, lifetime > 0,
              let address = socketAddress(localAddress, port: 0) else { return .unavailable }
        if let suggestedExternalAddress {
            guard socketAddress(suggestedExternalAddress, port: 0) != nil,
                  LANInterfaceAddresses.globalIP(suggestedExternalAddress) == suggestedExternalAddress else { return .unavailable }
        }
        let session = Session(localIP: withUnsafeBytes(of: address.sin_addr) { Array($0) },
                              internalPort: internalPort, lifetime: lifetime, exchange: exchange)
        return await withTaskCancellationHandler {
            await session.perform { session.create(externalPort: suggestedExternalPort, address: suggestedExternalAddress) }
        } onCancel: {
            session.cancelled.withLock { $0 = true }
        }
    }

    private static func socketAddress(_ literal: String, port: UInt16) -> sockaddr_in? {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, literal, &address.sin_addr) == 1 else { return nil }
        return address
    }

    private static func exchange(_ request: [UInt8], from source: sockaddr_in, to peer: sockaddr_in,
                                 waits: [Int32]) -> [UInt8]? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var direct: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_DONTROUTE, &direct, socklen_t(MemoryLayout.size(ofValue: direct))) == 0 else { return nil }
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeBytes(of: source) { bind(fd, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), length) }
        guard bound == 0 else { return nil }
        let connected = withUnsafeBytes(of: peer) { connect(fd, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), length) }
        guard connected == 0 else { return nil }
        // A connected socket only accepts replies from the requested gateway and UDP port.
        for wait in waits {
            guard request.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == request.count else { return nil }
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&ready, 1, wait) != 1 { continue }
            guard ready.revents & Int16(POLLIN) != 0 else { return nil }
            var response = [UInt8](repeating: 0, count: 1101)
            let count = response.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if (1...1100).contains(count) { return Array(response.prefix(count)) }
        }
        return nil
    }

    private struct Mapping {
        let address: String
        let port: UInt16
        let lifetime: UInt32
    }

    private enum MappingError: Error { case unconfirmed }

    // Each mapping serializes create/renew/remove off the cooperative executor.
    // A delayed renewal cannot recreate a mapping once remove has run.
    private final class Session: @unchecked Sendable {
        let queue = DispatchQueue(label: "dev.hideden.jika.gateway-datagram", qos: .utility)
        let localIP: [UInt8]
        let internalPort: UInt16
        let lifetime: UInt32
        let exchange: Exchange
        let nonce = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
        var pcp = true
        var preferFailure = true
        var retired = false
        var originalNATPMPAddress: String?
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        init(localIP: [UInt8], internalPort: UInt16, lifetime: UInt32, exchange: @escaping Exchange) {
            self.localIP = localIP
            self.internalPort = internalPort
            self.lifetime = lifetime
            self.exchange = exchange
        }

        func perform<T>(_ action: @escaping @Sendable () -> T) async -> T {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: action()) }
            }
        }

        func create(externalPort: UInt16, address: String?) -> GatewayMappingAttempt {
            // Read-only probes keep a non-PCP gateway from receiving a speculative MAP.
            let announce = exchange(pcpHeader(opcode: 0, lifetime: 0), [450])
            // A PCP server may implement MAP without ANNOUNCE (UNSUPP_OPCODE).
            if let announce, announce.count >= 24, announce[0] == 2, announce[1] == 128 {
                guard announce[3] == 0 || announce[3] == 4 else { return .unavailable }
            } else {
                pcp = false
            }
            let mapped: Mapping
            do {
                guard let result = try map(externalPort: externalPort, address: address) else { return .unavailable }
                mapped = result
            } catch {
                remove()
                return .uncertain
            }
            guard acceptable(mapped, minLifetime: 1) else { return .uncertain }
            return .granted(GatewayPortLease(externalAddress: mapped.address, externalPort: mapped.port,
                                    lifetime: mapped.lifetime, method: pcp ? "PCP" : "NAT-PMP",
                                    renew: { await self.perform { self.renew(mapped) } },
                                    remove: { await self.perform { self.remove() } }))
        }

        func renew(_ previous: Mapping) -> Bool {
            guard !retired, let mapped = try? map(externalPort: previous.port, address: previous.address) else { return false }
            guard acceptable(mapped, minLifetime: previous.lifetime) else { return false }
            if mapped.port != previous.port || mapped.address != previous.address {
                remove()
                return false
            }
            return true
        }

        func acceptable(_ mapped: Mapping, minLifetime: UInt32) -> Bool {
            guard mapped.port > 0, (minLifetime...lifetime).contains(mapped.lifetime),
                  LANInterfaceAddresses.globalIP(mapped.address) == mapped.address else {
                remove()
                return false
            }
            return true
        }

        func map(externalPort: UInt16, address: String? = nil) throws -> Mapping? {
            let publicIP: String
            if pcp {
                publicIP = address ?? "0.0.0.0"
            } else {
                guard let current = natPMPAddress(), address == nil || address == current else { return nil }
                originalNATPMPAddress = current
                publicIP = current
            }

            func sendMap() -> [UInt8]? {
                exchange(mapRequest(externalPort: externalPort, address: publicIP, lifetime: lifetime), pcp ? [900] : [250, 500])
            }
            guard !cancelled.withLock({ $0 }) else { return nil }
            var reply = sendMap()
            // PREFER_FAILURE is optional. A server rejecting this option has
            // not created a mapping. The caller checks the assigned endpoint.
            if pcp, preferFailure, let data = reply, data.count >= 24,
               data[0] == 2, data[1] == 129, data[3] == 5 {
                preferFailure = false
                guard !cancelled.withLock({ $0 }) else { return nil }
                reply = sendMap()
            }
            // A lost or malformed reply after a MAP may conceal a live lease.
            // Only an explicit rejection lets the caller try another port.
            guard let data = reply else { throw MappingError.unconfirmed }
            if pcp {
                guard data.count >= 24, data[0] == 2, data[1] == 129 else { throw MappingError.unconfirmed }
                guard data[3] == 0 else { return nil }
                guard data.count >= 60, data.count.isMultiple(of: 4), data[24..<36].elementsEqual(nonce),
                      data[36] == 17, u16(data, 40) == internalPort,
                      data[44..<56].elementsEqual(Self.v4Prefix) else { throw MappingError.unconfirmed }
                return Mapping(address: ipString(data[56..<60]), port: u16(data, 42), lifetime: u32(data, 4))
            }
            guard data.count >= 8, data[0] == 0, data[1] == 129 else { throw MappingError.unconfirmed }
            guard u16(data, 2) == 0 else { return nil }
            guard data.count == 16, u16(data, 8) == internalPort else { throw MappingError.unconfirmed }
            return Mapping(address: publicIP, port: u16(data, 10), lifetime: u32(data, 12))
        }

        func remove() {
            guard !retired else { return }
            retired = true
            // Never send wildcard deletions. PCP uses the original 96-bit nonce;
            // NAT-PMP keys deletion by the bound source IP, UDP and internal port.
            // A new LAN can reuse both private addresses. Let the old finite
            // mapping expire if we cannot recognize its gateway after a roam.
            if !pcp {
                guard let originalNATPMPAddress, natPMPAddress() == originalNATPMPAddress else { return }
            }
            let request = mapRequest(externalPort: 0, address: "0.0.0.0", lifetime: 0)
            _ = exchange(request, pcp ? [900] : [250, 500])
        }

        private func natPMPAddress() -> String? {
            guard let data = exchange([0, 0], [250, 500]), data.count == 12,
                  data.prefix(4).elementsEqual([0, 128, 0, 0]) else { return nil }
            return LANInterfaceAddresses.globalIP(ipString(data.suffix(4)))
        }

        private static let v4Prefix = [UInt8](repeating: 0, count: 10) + [255, 255]

        private func pcpHeader(opcode: UInt8, lifetime: UInt32) -> [UInt8] {
            [2, opcode, 0, 0] + bytes(lifetime) + Self.v4Prefix + localIP
        }

        private func mapRequest(externalPort: UInt16, address: String, lifetime: UInt32) -> [UInt8] {
            if pcp {
                var result = pcpHeader(opcode: 1, lifetime: lifetime)
                result += nonce + [17, 0, 0, 0] // UDP
                result += bytes(internalPort) + bytes(externalPort)
                result += Self.v4Prefix + address.split(separator: ".").compactMap { UInt8($0) }
                // A different port would not match the already-signaled ICE endpoint.
                if lifetime > 0 && preferFailure { result += [2, 0, 0, 0] } // PREFER_FAILURE
                return result
            }
            return [0, 1, 0, 0] + bytes(internalPort) + bytes(externalPort) + bytes(lifetime)
        }

        private func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
            withUnsafeBytes(of: value.bigEndian) { Array($0) }
        }

        private func u16(_ data: [UInt8], _ index: Int) -> UInt16 {
            UInt16(data[index]) << 8 | UInt16(data[index + 1])
        }

        private func u32(_ data: [UInt8], _ index: Int) -> UInt32 {
            UInt32(u16(data, index)) << 16 | UInt32(u16(data, index + 2))
        }

        private func ipString(_ bytes: ArraySlice<UInt8>) -> String {
            bytes.map { String($0) }.joined(separator: ".")
        }
    }
}
