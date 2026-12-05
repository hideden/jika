import Darwin
import Foundation

/// Resolves only the default routers supplied by the path on this interface.
enum LANGatewayNeighbors {
    private static let headerSize = MemoryLayout<rt_msghdr>.size

    static func resolve(ips: Set<String>, on interface: Int) -> [LANGateway] {
        guard !ips.isEmpty else { return [] }
        var mib = [CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_FLAGS, RTF_LLINFO]
        // The size may change between the estimate and the read.
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return [] }
            var data = Data(count: size)
            let status = data.withUnsafeMutableBytes { sysctl(&mib, 6, $0.baseAddress, &size, nil, 0) }
            if status == 0 {
                return data.withUnsafeBytes { parse(UnsafeRawBufferPointer(rebasing: $0.prefix(size)), ips: ips, on: interface) }
            }
            if errno != ENOMEM { break }
        }
        return []
    }

    static func parse(_ table: UnsafeRawBufferPointer, ips: Set<String>, on interface: Int) -> [LANGateway] {
        var found: [LANGateway] = []
        var offset = 0
        while table.count - offset >= headerSize {
            let length = Int(table.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard length >= headerSize, length <= table.count - offset else { return [] }
            let record = UnsafeRawBufferPointer(rebasing: table[offset..<(offset + length)])
            if let gateway = gateway(in: record, ips: ips, on: interface) { found.append(gateway) }
            offset += length
        }
        return offset == table.count ? found : []
    }

    private static func gateway(in record: UnsafeRawBufferPointer, ips: Set<String>, on interface: Int) -> LANGateway? {
        let header = record.loadUnaligned(as: rt_msghdr.self)
        let addresses = RTA_DST | RTA_GATEWAY  // first two sockaddrs after the header
        guard header.rtm_version == RTM_VERSION, header.rtm_type == RTM_GET, header.rtm_index == interface,
              header.rtm_flags & RTF_LLINFO != 0, header.rtm_addrs & addresses == addresses,
              record.count >= headerSize + 2 else { return nil }
        let destinationLength = Int(record[headerSize])
        let link = headerSize + ((destinationLength + 3) & ~3)
        guard link + 8 <= record.count, record[link + 1] == AF_LINK,
              record.loadUnaligned(fromByteOffset: link + 2, as: UInt16.self) == interface,
              record[link + 6] == 6 else { return nil }
        let nameLength = Int(record[link + 5])
        let linkLength = Int(record[link])
        guard 8 + nameLength + 6 <= linkLength, link + linkLength <= record.count else { return nil }

        let family = Int32(record[headerSize + 1])
        let addressOffset: Int
        let addressLength: Int
        switch family {
        case AF_INET: (addressOffset, addressLength) = (4, 4)
        case AF_INET6: (addressOffset, addressLength) = (8, 16)
        default: return nil
        }
        guard addressOffset + addressLength <= destinationLength else { return nil }
        let start = headerSize + addressOffset
        var address = Array(record[start..<(start + addressLength)])
        if family == AF_INET6, address[0] == 0xfe, address[1] & 0xc0 == 0x80 {
            // BSD may embed the interface index in a link-local address.
            let scope = Int(address[2]) << 8 | Int(address[3])
            guard scope == 0 || scope == interface else { return nil }
            address[2] = 0
            address[3] = 0
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let ip = String(cString: buffer)
        guard ips.contains(ip) else { return nil }
        let macStart = link + 8 + nameLength
        let mac = record[macStart..<(macStart + 6)].map { String(format: "%02x", $0) }.joined(separator: ":")
        return LANGateway(ip: ip, mac: mac)
    }
}
