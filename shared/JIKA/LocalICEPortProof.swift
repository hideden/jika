import CryptoKit
import Darwin
import Foundation

/// Checks whether WebKit's advertised UDP port actually accepts this peer
/// connection's ICE credentials on an IP of this device. Packets are bound to lo0.
enum LocalICEPortProof {
    static func verifiedPort(in sdp: String, address: String, includeRelatedPorts: Bool = false) async -> UInt16? {
        guard !Task.isCancelled, sdp.utf8.count <= JIKAProtocolSDP.maximumSDPBytes,
              LANInterfaceAddresses.canonicalIP(address) == address else { return nil }
        let interface = LANInterfaceAddresses.interfaceCategory(address)
        guard interface != "unknown", interface != "unassigned" else { return nil }
        let lines = sdp.split(whereSeparator: { $0.isNewline })
        guard let username = credential("a=ice-ufrag:", lines: lines),
              let password = credential("a=ice-pwd:", lines: lines) else { return nil }
        let localIsOfferer = lines.contains("a=setup:actpass")
        let ports = Set(lines.compactMap { line -> UInt16? in
            guard line.hasPrefix("a=candidate:") else { return nil }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp", fields[6] == "typ" else { return nil }
            let number: Substring
            if fields[7] == "host" {
                number = fields[5]
            } else if includeRelatedPorts, fields[7] == "srflx",
                      let related = fields.firstIndex(of: "rport"), related + 1 < fields.count {
                number = fields[related + 1]
            } else {
                return nil
            }
            guard let port = UInt16(number), port >= 1024 else { return nil }
            return port
        })
        guard !ports.isEmpty, ports.count <= 16 else { return nil }
        return await withTaskGroup(of: UInt16?.self) { group in
            for port in ports {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    let verified = probe(address: address, port: port, username: username, password: password, localIsOfferer: localIsOfferer)
                    return verified ? port : nil
                }
            }
            for await port in group {
                if let port { group.cancelAll(); return port }
            }
            return nil
        }
    }

    private static func credential(_ prefix: String, lines: [Substring]) -> String? {
        guard let line = lines.last(where: { $0.hasPrefix(prefix) }) else { return nil }
        let value = line.dropFirst(prefix.count)
        guard (4...256).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) && $0 != 58 }) else { return nil }
        return String(value)
    }

    // RFC 8489 short-term MESSAGE-INTEGRITY and RFC 8445 connectivity check.
    // No nomination. The password never leaves the process.
    private static func probe(address: String, port: UInt16, username: String, password: String, localIsOfferer: Bool) -> Bool {
        let family = address.contains(":") ? AF_INET6 : AF_INET
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var index = if_nametoindex("lo0")
        guard index > 0, setsockopt(fd, family == AF_INET ? IPPROTO_IP : IPPROTO_IPV6,
                                    family == AF_INET ? IP_BOUND_IF : IPV6_BOUND_IF,
                                    &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0 else { return false }
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var peer: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &peer) == 0, let peer else { return false }
        defer { freeaddrinfo(peer) }
        guard connect(fd, peer.pointee.ai_addr, peer.pointee.ai_addrlen) == 0 else { return false }

        let transaction = (0..<12).map { _ in UInt8.random(in: .min ... .max) }
        let key = SymmetricKey(data: Data(password.utf8))
        var bytes: [UInt8] = [0, 1, 0, 0, 0x21, 0x12, 0xa4, 0x42] + transaction
        let label = username + ":" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        append(0x0006, Array(label.utf8), to: &bytes) // USERNAME
        append(0x0024, [0x6e, 0, 0, 0xff], to: &bytes) // PRIORITY
        // A probe of the offerer's controlling agent identifies itself as controlled.
        append(localIsOfferer ? 0x8029 : 0x802a, (0..<8).map { _ in .random(in: .min ... .max) }, to: &bytes)
        length(bytes.count + 24 - 20, in: &bytes)
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(bytes), using: key)
        append(0x0008, Array(mac), to: &bytes)
        length(bytes.count + 8 - 20, in: &bytes)
        var crc: UInt32 = .max
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
        }
        var fingerprint = (~crc ^ 0x5354554e).bigEndian
        append(0x8028, withUnsafeBytes(of: &fingerprint) { Array($0) }, to: &bytes)
        guard bytes.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else { return false }

        var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&readable, 1, 180) == 1, readable.revents & Int16(POLLIN) != 0 else { return false }
        var response = [UInt8](repeating: 0, count: 1024)
        let size = response.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        guard size >= 44 else { return false }
        return authenticResponse(Array(response.prefix(size)), transaction: transaction, key: key)
    }

    private static func length(_ length: Int, in bytes: inout [UInt8]) {
        bytes[2] = UInt8(length >> 8)
        bytes[3] = UInt8(truncatingIfNeeded: length)
    }

    private static func append(_ attribute: UInt16, _ value: [UInt8], to bytes: inout [UInt8]) {
        bytes.append(contentsOf: [UInt8(attribute >> 8), UInt8(truncatingIfNeeded: attribute),
                                  UInt8(value.count >> 8), UInt8(truncatingIfNeeded: value.count)])
        bytes += value
        while !bytes.count.isMultiple(of: 4) { bytes.append(0) }
    }

    static func authenticResponse(_ bytes: [UInt8], transaction: [UInt8], key: SymmetricKey) -> Bool {
        // A signed Binding error (e.g. role conflict) proves ownership too.
        guard bytes.count >= 44, bytes[0] == 1, bytes[1] == 1 || bytes[1] == 0x11,
              bytes.count == 20 + Int(bytes[2]) * 256 + Int(bytes[3]),
              bytes[4..<8].elementsEqual([0x21, 0x12, 0xa4, 0x42]), bytes[8..<20].elementsEqual(transaction) else { return false }
        var index = 20
        while index + 4 <= bytes.count {
            let type = Int(bytes[index]) * 256 + Int(bytes[index + 1])
            let length = Int(bytes[index + 2]) * 256 + Int(bytes[index + 3])
            let end = index + 4 + length
            guard end <= bytes.count else { return false }
            if type == 8 {
                guard length == 20 else { return false }
                var authenticated = Array(bytes[..<index])
                self.length(end - 20, in: &authenticated)
                return HMAC<Insecure.SHA1>.isValidAuthenticationCode(Data(bytes[(index+4)..<end]),
                                                                    authenticating: Data(authenticated), using: key)
            }
            index = (end + 3) & ~3
        }
        return false
    }
}
