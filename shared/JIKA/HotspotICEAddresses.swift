import Foundation

/// The two IP addresses actually used by the interface-scoped Bonjour signaling connection.
struct HotspotICEAddresses: Equatable {
    let local: String
    let peer: String

    init?(local: String, peer: String) {
        guard let local = LANInterfaceAddresses.canonicalIP(local),
              let peer = LANInterfaceAddresses.canonicalIP(peer),
              local.contains(":") == peer.contains(":") else { return nil }
        self.local = local
        self.peer = peer
    }

    @MainActor
    func localDescription(_ sdp: String, firstMatchOnly: Bool = false,
                          resolve: @escaping @MainActor (String) async -> String? = { await LANInterfaceAddresses.resolvedICEHost($0) }) async throws -> String {
        let lines = try Self.lines(in: sdp)
        // A matching numeric host is usable immediately, even when another
        // interface has an mDNS name that will take time to resolve.
        if firstMatchOnly, let numeric = try? Self.restrict(lines, to: local, aliases: []) { return numeric }
        // WebKit can hide each host candidate behind a distinct mDNS name. Only
        // substitute the TCP path's IP if that exact candidate belongs to it.
        let aliases = Set(lines.compactMap { Self.hostCandidate($0) }.compactMap { LANInterfaceAddresses.iceHostName(String($0[4])) })
        let matching = await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
            for alias in aliases {
                group.addTask { @MainActor in await resolve(alias) == local ? alias : nil }
            }
            var result = Set<String>()
            for await alias in group {
                guard let alias else { continue }
                result.insert(alias)
                if firstMatchOnly { group.cancelAll(); break }
            }
            return result
        }
        try Task.checkCancellation()
        return try Self.restrict(lines, to: local, aliases: matching)
    }

    func remoteDescription(_ sdp: String) throws -> String {
        // A remote hostname is never evidence that an address belongs to the peer.
        try Self.restrict(Self.lines(in: sdp), to: peer, aliases: [])
    }

    func numericLocalDescription(_ sdp: String) throws -> String {
        try Self.restrict(Self.lines(in: sdp), to: local, aliases: [])
    }

    func localDescription(_ sdp: String, provenPort: UInt16) throws -> String {
        try Self.restrict(Self.lines(in: sdp), to: local, aliases: [], provenPort: provenPort)
    }

    private struct Unavailable: LocalizedError {
        var errorDescription: String? { L("transport.udp.candidates.unavailable") }
    }

    private static func lines(in sdp: String) throws -> [Substring] {
        guard sdp.utf8.count <= JIKAProtocolSDP.maximumSDPBytes, !sdp.utf8.contains(0) else { throw Unavailable() }
        let lines = sdp.split(whereSeparator: { $0.isNewline })
        guard lines.filter({ $0.hasPrefix("a=candidate:") }).count <= 64 else { throw Unavailable() }
        return lines
    }

    private static func hostCandidate(_ line: Substring) -> [Substring]? {
        guard line.hasPrefix("a=candidate:") else { return nil }
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp",
              UInt32(fields[3]) != nil, let port = UInt16(fields[5]), port != 0,
              fields[6] == "typ", fields[7] == "host" else { return nil }
        return fields
    }

    private static func restrict(_ lines: [Substring], to address: String, aliases: Set<String>, provenPort: UInt16? = nil) throws -> String {
        let ipFamily = address.contains(":") ? "IP6" : "IP4"
        var defaultPort: Substring?
        var kept = [String]()
        for line in lines {
            if line.hasPrefix("a=candidate:") {
                guard let fields = hostCandidate(line) else { continue }
                let host = String(fields[4])
                let matchesAlias = LANInterfaceAddresses.iceHostName(host).map(aliases.contains) == true
                guard matchesAlias || LANInterfaceAddresses.canonicalIP(host) == address || UInt16(fields[5]) == provenPort else { continue }
                // Preserve WebKit's foundation, priority and bound UDP port. Strip
                // optional related-address and network metadata from the wire.
                kept.append("\(fields[0]) 1 udp \(fields[3]) \(address) \(fields[5]) typ host")
                if defaultPort == nil { defaultPort = fields[5] }
            } else if !line.hasPrefix("a=remote-candidates:") && !line.hasPrefix("a=rtcp:") {
                kept.append(String(line))
            }
        }
        guard let defaultPort else { throw Unavailable() }
        // WebKit may have chosen a different interface for the default destination.
        // Keep the single data channel's m=/c= consistent with the advertised candidate.
        for index in kept.indices {
            if kept[index].hasPrefix("m=") {
                let media = kept[index].split(separator: " ")
                guard media.count == 4, media[0] == "m=application", media[1] != "0",
                      media[2] == "UDP/DTLS/SCTP", media[3] == "webrtc-datachannel" else { throw Unavailable() }
                kept[index] = "m=application \(defaultPort) UDP/DTLS/SCTP webrtc-datachannel"
            } else if kept[index].hasPrefix("c=") {
                kept[index] = "c=IN \(ipFamily) \(address)"
            } else if kept[index].hasPrefix("o=") {
                let origin = kept[index].split(separator: " ")
                guard origin.count == 6 else { throw Unavailable() }
                kept[index] = origin.prefix(3).joined(separator: " ") + " IN \(ipFamily) \(address)"
            }
        }
        return kept.joined(separator: "\r\n") + "\r\n"
    }
}
