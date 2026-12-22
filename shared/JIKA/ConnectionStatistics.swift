import Foundation
import Darwin

struct ConnectionStatistics: Decodable, Equatable {
    struct Candidate: Decodable, Equatable {
        var address: String?
        let port: UInt16?
        let protocolName: String?
        let candidateType: String?
        var relayProtocol: String? = nil
        var signaledAddresses: [String]? = nil

        // ICE still uses a UDP candidate when the client talks TCP or TLS
        // to its relay. Only a local candidate reports that client hop.
        var turnTransport: String? {
            guard candidateType == "relay", let value = relayProtocol?.uppercased(),
                  ["UDP", "TCP", "TLS"].contains(value) else { return nil }
            return value
        }

        var hasNumericAddress: Bool {
            address.map(Self.isNumericAddress) == true
        }

        private static func isNumericAddress(_ address: String) -> Bool {
            guard !address.isEmpty, !address.utf8.contains(0), address.utf8.count <= Int(INET6_ADDRSTRLEN) + Int(IFNAMSIZ) + 2 else {
                return false
            }
            let host = address.hasPrefix("[") && address.hasSuffix("]")
                ? String(address.dropFirst().dropLast()) : address
            var ipv4 = in_addr()
            if inet_pton(AF_INET, host, &ipv4) == 1 { return ipv4.s_addr != 0 }
            let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                let zone = parts[1].utf8
                guard !zone.isEmpty, zone.count < Int(IFNAMSIZ), zone.allSatisfy({
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                        $0 == 45 || $0 == 46 || $0 == 95
                }) else { return false }
            }
            guard let literal = parts.first else { return false }
            let ipv6Literal = String(literal)
            var ipv6 = in6_addr()
            return inet_pton(AF_INET6, ipv6Literal, &ipv6) == 1 && withUnsafeBytes(of: ipv6) { $0.contains { $0 != 0 } }
        }

        var numericSignaledAddresses: [String] {
            var addresses = [String]()
            for value in signaledAddresses ?? [] where Self.isNumericAddress(value) && !addresses.contains(value) {
                addresses.append(value)
                if addresses.count == 8 { break }
            }
            return addresses
        }

        var endpointText: String? {
            guard hasNumericAddress, let address else { return nil }
            guard let port else { return address }
            if address.contains(":") {
                let host = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                return "[\(host)]:\(port)"
            }
            return "\(address):\(port)"
        }

        fileprivate var diagramIP: String? {
            guard hasNumericAddress, let address else { return nil }
            return LANInterfaceAddresses.canonicalIP(address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        }
    }

    // WebRTC supplies candidate and traffic statistics. Interface addresses are
    // sampled by JIKA and are kept apart from the selected ICE endpoints.
    private enum CodingKeys: String, CodingKey {
        case localCandidate, remoteCandidate, connectionState, iceState, iceRole, sctpState
        case dtlsState, dtlsRole, tlsVersion, dtlsCipher, localFingerprint, remoteFingerprint
        case roundTripTimeSeconds, availableOutgoingBitsPerSecond, sent, received, remoteLANAddresses, peerSelectedLocalCandidate, peerObservedLocalCandidate
    }

    var localCandidate: Candidate?
    let remoteCandidate: Candidate?
    private(set) var peerSelectedLocalCandidate: Candidate?
    private(set) var peerObservedLocalCandidate: Candidate?
    var estimatedLocalSource: String?
    var localInterfaceAddresses: [String] = []
    private(set) var remoteLANAddresses: [String]?
    private var subnetRoute: DiagramRoute?

    enum DiagramRoute { case localNetwork, external, unknown }

    private var localSocketIP: String? { localCandidate?.diagramIP ?? peerObservedLocalCandidate?.diagramIP }
    private var remoteSocketIP: String? { remoteCandidate?.diagramIP ?? peerSelectedLocalCandidate?.diagramIP }

    /// Masked addresses, carrier ranges and host-to-host ICE alone do not identify a LAN.
    var diagramRoute: DiagramRoute {
        guard hasDirectUDPCandidatePair else { return .unknown }
        if let subnetRoute { return subnetRoute }
        let external = [localCandidate, remoteCandidate, peerObservedLocalCandidate].contains { candidate in
            guard let candidate, candidate.candidateType == "srflx" || candidate.candidateType == "prflx" else { return false }
            return LANInterfaceAddresses.globalIP(candidate.diagramIP) != nil
        }
        guard external else { return .unknown }
        // One shared public address can be a NAT hairpin on a single network.
        if let outsideLocal = observedPublicLocalIP, outsideLocal == remoteCandidate?.diagramIP { return .unknown }
        return .external
    }

    private var observedPublicLocalIP: String? {
        if let observed = peerObservedLocalCandidate { return LANInterfaceAddresses.globalIP(observed.diagramIP) }
        return LANInterfaceAddresses.globalIP(localCandidate?.diagramIP)
    }

    var localDiagramIP: String? {
        guard hasDirectUDPCandidatePair else { return nil }
        return diagramRoute == .external ? observedPublicLocalIP : localSocketIP
    }

    var remoteDiagramIP: String? {
        guard hasDirectUDPCandidatePair else { return nil }
        // A peer's report can identify its own socket behind NAT, not the public address in front of it.
        return diagramRoute == .external ? LANInterfaceAddresses.globalIP(remoteCandidate?.diagramIP) : remoteSocketIP
    }

    mutating func checkDiagramSubnet(_ interfaces: LANInterfaceAddresses.Snapshot) {
        subnetRoute = nil
        guard hasDirectUDPCandidatePair, let local = localSocketIP, let remoteCandidate else { return }
        let peerSocket = peerSelectedLocalCandidate
        let samePeerPort = remoteCandidate.port != nil && remoteCandidate.port == peerSocket?.port
        // The host's own socket cannot locate a masked reflexive candidate through NAT.
        let reportedHost = remoteCandidate.candidateType == "host" && samePeerPort ? peerSocket?.diagramIP : nil
        guard let remote = remoteCandidate.diagramIP ?? reportedHost,
              interfaces.sharesLAN(local: local, peer: remote) else { return }
        let remoteIsHost = remoteCandidate.candidateType == "host" || (samePeerPort && remote == peerSocket?.diagramIP)
        let translatedLocal = peerObservedLocalCandidate.map { $0.diagramIP != local || $0.port != localCandidate?.port } ?? false
        let endpointsAreHosts = localCandidate?.candidateType == "host" && !translatedLocal && remoteIsHost
        subnetRoute = endpointsAreHosts ? .localNetwork : .unknown
    }

    var hasDirectUDPCandidatePair: Bool {
        func isDirectUDP(_ candidate: Candidate?) -> Bool {
            guard let candidate, candidate.protocolName?.lowercased() == "udp" else { return false }
            switch candidate.candidateType {
            case "host", "srflx", "prflx": return true
            default: return false
            }
        }
        return isDirectUDP(localCandidate) && isDirectUDP(remoteCandidate)
    }

    var needsPeerAddressReport: Bool {
        // An empty list is still a reply for the current selected pair.
        hasDirectUDPCandidatePair && remoteLANAddresses == nil &&
            (localCandidate?.hasNumericAddress == false || remoteCandidate?.hasNumericAddress == false)
    }

    enum EndpointAddress: Equatable {
        case selected(String)
        case peerSelectedLocal(String, observedPort: UInt16?)
        case peerObservedLocal(String, localPort: UInt16?)
        case routeSource(String, interfaces: [String])
        case interfaces([String])
        case signaled([String])
        case undisclosed
    }

    var localEndpointAddress: EndpointAddress {
        if localCandidate?.hasNumericAddress != true, hasDirectUDPCandidatePair {
            if let observed = peerObservedLocalCandidate, let endpoint = observed.endpointText {
                let localPort = localCandidate?.port
                return .peerObservedLocal(endpoint, localPort: localPort != observed.port ? localPort : nil)
            }
            if let estimatedLocalSource { return .routeSource(estimatedLocalSource, interfaces: localInterfaceAddresses) }
        }
        return endpointAddress(localCandidate, interfaces: localInterfaceAddresses)
    }

    var remoteEndpointAddress: EndpointAddress {
        if remoteCandidate?.hasNumericAddress != true, hasDirectUDPCandidatePair,
           let peer = peerSelectedLocalCandidate, let endpoint = peer.endpointText {
            // NAT may translate either address or port. The peer's selected local socket is
            // still meaningful even if our remote ICE endpoint is hidden or peer-reflexive.
            let observedPort = remoteCandidate?.port
            return .peerSelectedLocal(endpoint, observedPort: observedPort != peer.port ? observedPort : nil)
        }
        return endpointAddress(remoteCandidate, interfaces: hasDirectUDPCandidatePair ? remoteLANAddresses ?? [] : [])
    }

    private func endpointAddress(_ candidate: Candidate?, interfaces: [String]) -> EndpointAddress {
        if let endpoint = candidate?.endpointText { return .selected(endpoint) }
        if !interfaces.isEmpty { return .interfaces(interfaces) }
        if let signaled = candidate?.numericSignaledAddresses, !signaled.isEmpty { return .signaled(signaled) }
        return .undisclosed
    }

    let connectionState: String?
    let iceState: String?
    let iceRole: String?
    let sctpState: String?
    let dtlsState: String?
    let dtlsRole: String?
    let tlsVersion: String?
    let dtlsCipher: String?
    let localFingerprint: String?
    let remoteFingerprint: String?
    let roundTripTimeSeconds: Double?
    let availableOutgoingBitsPerSecond: Double?

    private struct Counter: Decodable, Equatable {
        enum Scope: String, Decodable {
            case transport
            case applicationPayload = "data-channel"
        }

        let id: String
        let scope: Scope
        let bytes: UInt64
        let timestampMilliseconds: Double?

        func bitsPerSecond(since previous: Self?) -> Double? {
            guard let previous, id == previous.id, scope == previous.scope, bytes >= previous.bytes,
                  let now = timestampMilliseconds, let before = previous.timestampMilliseconds,
                  now > before else { return nil }
            return Double(bytes - previous.bytes) * 8000 / (now - before)
        }
    }

    private let sent: Counter?
    private let received: Counter?
    private var sessionID: UUID?
    private(set) var sendBitsPerSecond: Double?
    private(set) var receiveBitsPerSecond: Double?

    var bytesSent: UInt64? { sent?.bytes }
    var bytesReceived: UInt64? { received?.bytes }
    var sentAsApplicationPayload: Bool { sent?.scope == .applicationPayload }
    var receivedAsApplicationPayload: Bool { received?.scope == .applicationPayload }

    static func sample(json: String, sessionID: UUID, since previous: Self?) throws -> Self {
        var sample = try JSONDecoder().decode(Self.self, from: Data(json.utf8))
        sample.sessionID = sessionID
        // JS only forwards authenticated information for the currently selected path.
        // Check its address before trimming the displayed list.
        sample.peerSelectedLocalCandidate = sample.peerSelectedLocalCandidate.flatMap { peer in
            guard sample.hasDirectUDPCandidatePair, peer.protocolName?.lowercased() == "udp",
                  peer.candidateType == "host", let port = peer.port, port > 0, let ip = peer.address,
                  sample.remoteLANAddresses?.contains(ip) == true, LANInterfaceAddresses.validated([ip]) == [ip]
            else { return nil }
            return peer
        }
        sample.remoteLANAddresses = sample.remoteLANAddresses.map { LANInterfaceAddresses.validated($0) }
        sample.peerObservedLocalCandidate = sample.peerObservedLocalCandidate.flatMap { observed in
            guard sample.hasDirectUDPCandidatePair, observed.protocolName?.lowercased() == "udp",
                  ["host", "srflx", "prflx"].contains(observed.candidateType ?? ""),
                  let port = observed.port, port > 0, let ip = observed.address,
                  let canonical = LANInterfaceAddresses.validated([ip]).first else { return nil }
            var result = observed
            result.address = canonical
            return result
        }
        if let previous, previous.sessionID == sessionID {
            sample.sendBitsPerSecond = sample.sent?.bitsPerSecond(since: previous.sent)
            sample.receiveBitsPerSecond = sample.received?.bitsPerSecond(since: previous.received)
        }
        return sample
    }
}
