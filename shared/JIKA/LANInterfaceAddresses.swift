import Darwin

/// Device interface diagnostics, separate from WebRTC's selected ICE endpoint.
enum LANInterfaceAddresses {
    static let limit = 8

    private enum Scope: Int {
        case privateIPv4, globalIPv4, uniqueLocalIPv6, globalIPv6, linkLocalIPv4, linkLocalIPv6
    }

    private struct Address: Hashable {
        let literal: String
        let scope: Scope
    }

    /// A subnet assigned to an active Wi-Fi or Ethernet interface.
    struct Subnet {
        private let local: [UInt8]
        private let mask: [UInt8]

        init?(local: String, netmask: String) {
            guard let local = Self.bytes(local), let mask = Self.bytes(netmask),
                  local.count == mask.count, mask.contains(where: { $0 != 0 }) else { return nil }
            self.local = local
            self.mask = mask
        }

        fileprivate func includes(local source: String, peer: String) -> Bool {
            guard Self.bytes(source) == local, let destination = Self.bytes(peer),
                  destination.count == local.count else { return false }
            // A carrier can assign addresses from 100.64.0.0/10 to unrelated subscribers.
            if local.count == 4, local[0] == 100, (64...127).contains(local[1]) { return false }
            return local.indices.allSatisfy { (local[$0] & mask[$0]) == (destination[$0] & mask[$0]) }
        }

        private static func bytes(_ ip: String) -> [UInt8]? {
            let literal = String(ip.prefix { $0 != "%" })
            var v4 = in_addr()
            if inet_pton(AF_INET, literal, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
            var v6 = in6_addr()
            guard inet_pton(AF_INET6, literal, &v6) == 1 else { return nil }
            return withUnsafeBytes(of: v6) { Array($0) }
        }
    }

    static func globalIP(_ literal: String?) -> String? {
        guard let literal, let ip = numericLANAddress(literal),
              ip.scope == .globalIPv4 || ip.scope == .globalIPv6 else { return nil }
        return ip.literal
    }

    static func canonicalIP(_ literal: String) -> String? {
        numericLANAddress(literal)?.literal
    }

    struct Snapshot {
        let onDevice: [String]
        let shareableLAN: [String]
        // Exact lookups also consider link-local addresses omitted from the UI.
        private let assignedAddresses: Set<String>
        private let assignedLAN: Set<String>
        private let subnets: [Subnet]

        init(lan: [String] = [], other: [String] = [], subnets: [Subnet] = []) {
            self.subnets = subnets
            let lanAddresses = Set(lan.compactMap(numericLANAddress))
            let otherAddresses = Set(other.compactMap(numericLANAddress))
            assignedLAN = Set(lanAddresses.map(\.literal))
            assignedAddresses = assignedLAN.union(otherAddresses.map(\.literal))
            shareableLAN = validated(lan)
            // A cellular interface can have a private IPv4 and a globally routed IPv6 at once.
            // Both belong in local diagnostics. Only the peer-facing list is abbreviated.
            let routable = otherAddresses.filter {
                $0.scope != .linkLocalIPv4 && $0.scope != .linkLocalIPv6
            }
            onDevice = sortedAddresses(lanAddresses.union(routable)).map(\.literal)
        }

        func sharesLAN(local: String, peer: String) -> Bool {
            assignedLAN.contains(local) && subnets.contains { $0.includes(local: local, peer: peer) }
        }

        func selectedICEAddress(from records: Set<String>) -> String? {
            guard records.count == 1, let raw = records.first, let ip = numericLANAddress(raw)?.literal,
                  assignedAddresses.contains(ip) else { return nil }
            return ip
        }

        func shareableLAN(includingSelected ip: String?) -> [String] {
            guard let ip, assignedLAN.contains(ip), !shareableLAN.contains(ip) else { return shareableLAN }
            return [ip] + shareableLAN.prefix(LANInterfaceAddresses.limit - 1)
        }
    }

    static func current() -> Snapshot {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return Snapshot() }
        defer { freeifaddrs(head) }

        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        defer { if descriptor >= 0 { close(descriptor) } }

        var lan = [String]()
        var other = [String]()
        var subnets = [Subnet]()
        var interfaceTypes = [String: Bool]()
        var entry: UnsafeMutablePointer<ifaddrs>? = head
        while let item = entry {
            let interface = item.pointee
            entry = interface.ifa_next
            guard let name = interface.ifa_name, let address = interface.ifa_addr,
                  interface.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            let interfaceName = String(cString: name)
            let isLAN = interfaceTypes[interfaceName] ?? (descriptor >= 0 &&
                interface.ifa_flags & UInt32(IFF_POINTOPOINT) == 0 && isLANInterface(name, descriptor: descriptor))
            interfaceTypes[interfaceName] = isLAN
            var host = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN) + Int(IFNAMSIZ) + 1)
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if isLAN {
                    lan.append(ip)
                    if let mask = interface.ifa_netmask,
                       getnameinfo(mask, socklen_t(mask.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
                       let subnet = Subnet(local: ip, netmask: String(cString: host)) {
                        subnets.append(subnet)
                    }
                } else {
                    other.append(ip)
                }
            }
        }
        return Snapshot(lan: lan, other: other, subnets: subnets)
    }

    /// The source Darwin would use for a new UDP socket. WebRTC may bind a different interface.
    static func routeSource(to peerAddress: String, port: UInt16) -> String? {
        guard port != 0, let peer = numericLANAddress(peerAddress),
              peer.scope != .linkLocalIPv4 && peer.scope != .linkLocalIPv6 else { return nil }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(peer.literal, String(port), &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }
        let target = result.pointee
        let descriptor = socket(target.ai_family, target.ai_socktype, target.ai_protocol)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // UDP connect selects a route without sending a datagram.
        guard connect(descriptor, target.ai_addr, target.ai_addrlen) == 0 else { return nil }
        var local = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let resolved = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length) == 0 &&
                    getnameinfo($0, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            }
        }
        guard resolved, let ip = numericLANAddress(String(cString: host)), current().onDevice.contains(ip.literal)
        else { return nil }
        return ip.literal
    }

    private static func isLANInterface(_ name: UnsafePointer<CChar>, descriptor: Int32) -> Bool {
        var request = ifreq()
        let fits = withUnsafeMutableBytes(of: &request.ifr_name) { buffer in
            strlcpy(buffer.bindMemory(to: CChar.self).baseAddress!, name, buffer.count) < buffer.count
        }
        // sys/sockio.h defines SIOCGIFFUNCTIONALTYPE as _IOWR('i', 173, struct ifreq).
        // Swift imports ioctl and the interface type constants, but not that C macro.
        let command = UInt(IOC_INOUT) | UInt(MemoryLayout<ifreq>.size) << 16 | UInt(UInt8(ascii: "i")) << 8 | 173
        guard fits, ioctl(descriptor, command, &request) == 0 else { return false }
        let type = request.ifr_ifru.ifru_functional_type
        return type == IFRTYPE_FUNCTIONAL_WIFI_INFRA || type == IFRTYPE_FUNCTIONAL_WIRED
    }

    private static func sortedAddresses(_ addresses: Set<Address>) -> [Address] {
        addresses.sorted {
            ($0.scope.rawValue, $0.literal) < ($1.scope.rawValue, $1.literal)
        }
    }

    static func validated(_ raw: [String]) -> [String] {
        let addresses = sortedAddresses(Set(raw.compactMap(numericLANAddress)))
        let hasSiteAddress = addresses.contains { $0.scope == .privateIPv4 || $0.scope == .uniqueLocalIPv6 }
        var globalFamilies = Set<Scope>()
        let selected = addresses.filter { address in
            switch address.scope {
            case .globalIPv4, .globalIPv6:
                // On globally addressed LANs publish one address per family, only as a fallback.
                return !hasSiteAddress && globalFamilies.insert(address.scope).inserted
            default:
                return true
            }
        }
        return selected.prefix(limit).map(\.literal)
    }

    private static func ipv4Scope(_ bytes: UnsafeRawBufferPointer) -> Scope? {
        switch (bytes[0], bytes[1], bytes[2]) {
        case (10, _, _), (172, 16...31, _), (192, 168, _), (100, 64...127, _): return .privateIPv4
        case (169, 254, 1...254): return .linkLocalIPv4
        // IANA special-use blocks, including documentation and benchmarking.
        case (0, _, _), (127, _, _), (224..., _, _), (169, 254, _),
             (192, 0, 0), (192, 0, 2), (192, 31, 196), (192, 52, 193), (192, 88, 99), (192, 175, 48),
             (198, 18...19, _), (198, 51, 100), (203, 0, 113): return nil
        default: return .globalIPv4
        }
    }

    private static func ipv6Scope(_ bytes: UnsafeRawBufferPointer) -> Scope? {
        if bytes[0] & 0xfe == 0xfc { return .uniqueLocalIPv6 }
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return .linkLocalIPv6 }
        guard bytes[0] & 0xe0 == 0x20 else { return nil }
        // Exclude IETF protocol assignments, both documentation prefixes, 6to4 and AS112.
        let first = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        let second = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        if first == 0x2001 && (second < 0x0200 || second == 0x0db8) { return nil }
        if first == 0x2002 || (first == 0x3fff && second < 0x1000) { return nil }
        if first == 0x2620 && second == 0x004f && bytes[4] == 0x80 && bytes[5] == 0 { return nil }
        return .globalIPv6
    }

    private static func numericLANAddress(_ raw: String) -> Address? {
        guard !raw.isEmpty, raw.utf8.count <= Int(INET6_ADDRSTRLEN) + Int(IFNAMSIZ),
              !raw.utf8.contains(0) else { return nil }
        let parts = raw.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        let literal = String(parts[0])
        var result = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var v4 = in_addr()
        if parts.count == 1, inet_pton(AF_INET, literal, &v4) == 1 {
            guard let scope = withUnsafeBytes(of: v4, ipv4Scope),
                  inet_ntop(AF_INET, &v4, &result, socklen_t(result.count)) != nil else { return nil }
            return Address(literal: String(cString: result), scope: scope)
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, literal, &v6) == 1,
              let scope = withUnsafeBytes(of: v6, ipv6Scope) else { return nil }
        if parts.count == 2 {
            // A zone identifier belongs to the reporting device, not its peer.
            let zone = parts[1].utf8
            guard scope == .linkLocalIPv6, !zone.isEmpty, zone.count < Int(IFNAMSIZ), zone.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                    $0 == 45 || $0 == 46 || $0 == 95
            }) else { return nil }
        }
        guard inet_ntop(AF_INET6, &v6, &result, socklen_t(result.count)) != nil else { return nil }
        return Address(literal: String(cString: result), scope: scope)
    }
}
