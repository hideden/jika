import Darwin
import Foundation

/// STUN Binding + the RFC 5780 behavior discovery attributes. These probes
/// carry only a random transaction ID and, optionally, a change request.
struct STUNBinding: Equatable {
    typealias Endpoint = STUNPortObservation.Endpoint
    let mapped: Endpoint
    var origin: Endpoint?
    var other: Endpoint?

    enum Change: UInt8 { case none = 0, port = 2, both = 6 }

    private static let cookie: [UInt8] = [0x21, 0x12, 0xa4, 0x42]

    static func request(transaction: [UInt8], change: Change) -> [UInt8] {
        let attr: [UInt8] = change == .none ? [] : [0, 3, 0, 4, 0, 0, 0, change.rawValue]
        return [0, 1, 0, UInt8(attr.count)] + cookie + transaction + attr
    }

    /// No redirects, legacy MAPPED-ADDRESS fallback or reflected local
    /// addresses. Walk padded attributes and reject ambiguous duplicates.
    static func parse(_ packet: [UInt8], transaction: [UInt8], includeBehavior: Bool = true) -> Self? {
        guard transaction.count == 12, (32...2048).contains(packet.count), packet.count.isMultiple(of: 4),
              packet.prefix(2).elementsEqual([1, 1]), packet[4..<8].elementsEqual(cookie),
              packet[8..<20].elementsEqual(transaction), read16(packet, 2) == packet.count - 20 else { return nil }
        var position = 20
        var mapped: Endpoint?
        var origin: Endpoint?
        var other: Endpoint?
        while position < packet.count {
            let type = read16(packet, position)
            let count = read16(packet, position + 2)
            let value = position + 4
            position = value + ((count + 3) & ~3)
            guard position <= packet.count else { return nil }
            guard type == 0x0020 || (includeBehavior && (type == 0x802b || type == 0x802c)) else { continue }
            guard (count == 8 && packet[value + 1] == 1) || (count == 20 && packet[value + 1] == 2) else { return nil }
            var port = UInt16(read16(packet, value + 2))
            var bytes = Array(packet[(value + 4)..<(value + count)])
            if type == 0x0020 {
                port ^= 0x2112
                let mask = cookie + transaction
                for i in bytes.indices { bytes[i] ^= mask[i] }
            }
            var literal = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard port != 0,
                  inet_ntop(count == 8 ? AF_INET : AF_INET6, bytes, &literal, socklen_t(literal.count)) != nil,
                  let ip = LANInterfaceAddresses.globalIP(String(cString: literal)) else { return nil }
            let endpoint = Endpoint(ip: ip, port: port)
            switch type {
            case 0x0020: guard mapped == nil else { return nil }; mapped = endpoint
            case 0x802b: guard origin == nil else { return nil }; origin = endpoint
            default: guard other == nil else { return nil }; other = endpoint
            }
        }
        guard let mapped else { return nil }
        return Self(mapped: mapped, origin: origin, other: other)
    }

    private static func read16(_ bytes: [UInt8], _ i: Int) -> Int {
        Int(bytes[i]) << 8 | Int(bytes[i + 1])
    }

    /// Limit public probes to the two STUN service ports. An arbitrary address
    /// in a STUN attribute must never be used to contact a LAN service.
    func alternative(to primary: Endpoint) -> Endpoint? {
        guard origin == primary, primary.port == 3478, let other, other.port == 3479,
              !other.ip.contains(":"), LANInterfaceAddresses.globalIP(other.ip) == other.ip,
              other.ip != primary.ip, other.ip != mapped.ip else { return nil }
        return other
    }
}
