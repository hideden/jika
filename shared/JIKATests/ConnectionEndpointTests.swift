import XCTest
@testable import JIKA

final class ConnectionEndpointTests: XCTestCase {
    func testPortUsesPlainDigitsEvenWhenShownSeparately() {
        let candidate = ConnectionStatistics.Candidate(address: nil, port: 56555, protocolName: "udp", candidateType: "host")
        XCTAssertTrue(candidate.portLabel?.hasSuffix("56555") == true)
        XCTAssertNil(ConnectionStatistics.Candidate(address: nil, port: nil, protocolName: "udp", candidateType: "host").portLabel)
    }

    @MainActor
    func testRelayLabelHasOnePathBeforeAndAfterFirstStatisticsSample() throws {
        let relay = L("connection.route.relayed")
        XCTAssertEqual(ConnectionLatencyLabel.summary(nil, includePath: true, relayed: true), relay)
        for (local, remote) in [("relay", "srflx"), ("srflx", "relay")] {
            let sample = try ConnectionStatistics.sample(json: """
                {"localCandidate":{"candidateType":"\(local)","protocolName":"udp"},
                 "remoteCandidate":{"candidateType":"\(remote)","protocolName":"udp"},
                 "roundTripTimeSeconds":0.026}
                """, sessionID: UUID(), since: nil)
            let summary = ConnectionLatencyLabel.summary(sample, includePath: true, relayed: true)
            XCTAssertEqual(summary.components(separatedBy: relay).count, 2)
            XCTAssertEqual(summary, relay + " · UDP · 26 ms")
            XCTAssertEqual(ConnectionLatencyLabel.summary(sample, includePath: false, relayed: true), "26 ms")
        }
    }

    func testConnectionPathUsesSelectedCandidatesEvenWhenAddressesAreHidden() throws {
        func path(local: String, remote: String?, relayProtocol: String? = nil) throws -> String? {
            func candidate(_ kind: String) -> [String: String] { ["candidateType": kind, "protocolName": "udp"] }
            var report = ["localCandidate": candidate(local)]
            report["localCandidate"]?["relayProtocol"] = relayProtocol
            report["remoteCandidate"] = remote.map(candidate)
            let json = try JSONEncoder().encode(report)
            return try JSONDecoder().decode(ConnectionStatistics.self, from: json).connectionPath
        }
        XCTAssertEqual(try path(local: "host", remote: "host"), L("connection.route.direct") + " · UDP")
        XCTAssertEqual(try path(local: "srflx", remote: "prflx"), L("connection.route.direct.external") + " · UDP")
        XCTAssertEqual(try path(local: "relay", remote: "host"), L("connection.route.relayed") + " · UDP")
        XCTAssertEqual(try path(local: "relay", remote: "host", relayProtocol: "tcp"), L("connection.route.relayed") + " · TCP")
        XCTAssertEqual(try path(local: "relay", remote: "relay", relayProtocol: "tls"), L("connection.route.relayed") + " · TLS")
        XCTAssertEqual(try path(local: "host", remote: "relay", relayProtocol: "tls"), L("connection.route.relayed") + " · UDP")
        XCTAssertNil(try path(local: "host", remote: nil))
        XCTAssertNil(try path(local: "host", remote: "unknown"))
    }

    func testDiagramLANRequiresTheSelectedSourceAndRealWiFiOrEthernetNetmask() throws {
        func route(_ local: String, _ remote: String, mask: String, onWiFi: Bool = true) throws -> ConnectionStatistics.DiagramRoute {
            let subnet = try XCTUnwrap(LANInterfaceAddresses.Subnet(local: local, netmask: mask))
            let interfaces = LANInterfaceAddresses.Snapshot(lan: onWiFi ? [local] : [], other: onWiFi ? [] : [local], subnets: [subnet])
            var sample = try ConnectionStatistics.sample(json: """
                {"localCandidate":{"candidateType":"host","protocolName":"udp","address":"\(local)","port":53000},
                 "remoteCandidate":{"candidateType":"host","protocolName":"udp","address":"\(remote)","port":56000}}
                """, sessionID: UUID(), since: nil)
            sample.checkDiagramSubnet(interfaces)
            XCTAssertEqual(sample.localDiagramIP, local)
            XCTAssertEqual(sample.remoteDiagramIP, remote)
            return sample.diagramRoute
        }
        XCTAssertEqual(try route("192.168.1.22", "192.168.1.32", mask: "255.255.255.192"), .localNetwork)
        XCTAssertEqual(try route("192.168.1.22", "192.168.1.132", mask: "255.255.255.192"), .unknown)
        XCTAssertEqual(try route("10.1.1.22", "10.1.1.32", mask: "255.255.255.0", onWiFi: false), .unknown)
        XCTAssertEqual(try route("100.64.1.22", "100.64.1.32", mask: "255.255.255.0"), .unknown)
        XCTAssertEqual(try route("2400:4151::2", "2400:4151::3", mask: "ffff:ffff:ffff:ffff::"), .localNetwork)
        XCTAssertEqual(try route("2400:2200::1", "2400:4151::2", mask: "ffff:ffff:ffff:ffff::", onWiFi: false), .unknown)
    }

    func testExternalDiagramUsesObservedAddressesOnTheirRespectiveSides() throws {
        var sample = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.22","port":49887},
             "remoteCandidate":{"candidateType":"srflx","protocolName":"udp","address":"2400:4151::2","port":59665},
             "peerObservedLocalCandidate":{"candidateType":"srflx","protocolName":"udp","address":"2400:2200::1","port":56000}}
            """, sessionID: UUID(), since: nil)
        XCTAssertEqual(sample.diagramRoute, .external)
        XCTAssertEqual(sample.localDiagramIP, "2400:2200::1")
        XCTAssertEqual(sample.remoteDiagramIP, "2400:4151::2")

        sample = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"srflx","protocolName":"udp","address":"2400:2200::1","port":49887},
             "remoteCandidate":{"candidateType":"prflx","protocolName":"udp","port":59665},
             "peerSelectedLocalCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.32","port":62050},
             "remoteLANAddresses":["192.168.1.32"]}
            """, sessionID: UUID(), since: nil)
        XCTAssertEqual(sample.diagramRoute, .external)
        XCTAssertEqual(sample.localDiagramIP, "2400:2200::1")
        XCTAssertNil(sample.remoteDiagramIP)

        // The two homes can have identically numbered private LANs. The remote host's
        // local socket does not locate our masked remote candidate on this LAN.
        sample = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.22","port":49887},
             "remoteCandidate":{"candidateType":"prflx","protocolName":"udp","port":59665},
             "peerObservedLocalCandidate":{"candidateType":"srflx","protocolName":"udp","address":"8.8.8.8","port":55887},
             "peerSelectedLocalCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.32","port":62050},
             "remoteLANAddresses":["192.168.1.32"]}
            """, sessionID: UUID(), since: nil)
        let subnet = try XCTUnwrap(LANInterfaceAddresses.Subnet(local: "192.168.1.22", netmask: "255.255.255.0"))
        sample.checkDiagramSubnet(.init(lan: ["192.168.1.22"], subnets: [subnet]))
        XCTAssertEqual(sample.diagramRoute, .external)
        XCTAssertEqual(sample.localDiagramIP, "8.8.8.8")
        XCTAssertNil(sample.remoteDiagramIP)

        for (local, remote) in [("8.8.8.8", "8.8.8.8"), ("100.64.1.1", "192.168.1.2")] {
            let hairpin = try ConnectionStatistics.sample(json: """
                {"localCandidate":{"candidateType":"srflx","protocolName":"udp","address":"\(local)","port":55000},
                 "remoteCandidate":{"candidateType":"srflx","protocolName":"udp","address":"\(remote)","port":56000}}
                """, sessionID: UUID(), since: nil)
            XCTAssertEqual(hairpin.diagramRoute, .unknown)
        }
    }

    func testDiagramLeavesEstimatesCandidatesAndRelayAddressesOut() throws {
        var masked = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"host","protocolName":"udp","address":"phone.local","signaledAddresses":["192.168.1.22"]},
             "remoteCandidate":{"candidateType":"host","protocolName":"udp","address":"mac.local"},
             "remoteLANAddresses":["192.168.1.32"]}
            """, sessionID: UUID(), since: nil)
        masked.estimatedLocalSource = "192.168.1.22"
        XCTAssertEqual(masked.diagramRoute, .unknown)
        XCTAssertNil(masked.localDiagramIP)
        XCTAssertNil(masked.remoteDiagramIP)
        let relay = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"relay","protocolName":"udp","address":"8.8.8.8"},
             "remoteCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.32"}}
            """, sessionID: UUID(), since: nil)
        XCTAssertEqual(relay.diagramRoute, .unknown)
        XCTAssertNil(relay.localDiagramIP)
        XCTAssertNil(relay.remoteDiagramIP)
    }

    func testOnlySelectedNumericAddressIsShownWithItsPortAsAnIP() {
        func candidate(_ address: String?) -> ConnectionStatistics.Candidate {
            .init(address: address, port: 5010, protocolName: "udp", candidateType: "host")
        }
        XCTAssertTrue(candidate("192.168.1.42").hasNumericAddress)
        XCTAssertEqual(candidate("192.168.1.42").endpointText, "192.168.1.42:5010")
        XCTAssertTrue(candidate("fe80::1%en0").hasNumericAddress)
        XCTAssertEqual(candidate("fe80::1%en0").endpointText, "[fe80::1%en0]:5010")
        XCTAssertTrue(candidate("[fd00::2]").hasNumericAddress)
        XCTAssertEqual(candidate("[fd00::2]").endpointText, "[fd00::2]:5010")
        XCTAssertFalse(candidate("opaque.local.").hasNumericAddress)
        XCTAssertNil(candidate("opaque.local.").endpointText)
        XCTAssertNil(candidate("peer.example").endpointText)
        XCTAssertNil(candidate("0.0.0.0").endpointText)
        XCTAssertNil(candidate("[::]").endpointText)
        XCTAssertFalse(candidate(nil).hasNumericAddress)
        XCTAssertNil(candidate(nil).endpointText)
    }

    func testInterfaceReportDoesNotReplaceSelectedCandidateOrSurviveLaterSamples() throws {
        let id = UUID()
        var sample = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.5","port":1234},
             "remoteCandidate":{"candidateType":"host","protocolName":"udp","address":"peer.local","port":5010},
             "remoteLANAddresses":["192.168.1.42","192.168.1.42","opaque.local."]}
            """, sessionID: id, since: nil)
        XCTAssertTrue(sample.hasDirectUDPCandidatePair)
        XCTAssertEqual(sample.remoteLANAddresses, ["192.168.1.42"])
        sample.localInterfaceAddresses = ["192.168.1.99"]
        XCTAssertEqual(sample.localEndpointAddress, .selected("192.168.1.5:1234"))
        XCTAssertEqual(sample.remoteEndpointAddress, .interfaces(["192.168.1.42"]))
        XCTAssertEqual(sample.remoteCandidate?.port, 5010)

        var changed = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"host","protocolName":"udp"},"remoteCandidate":{"candidateType":"srflx","protocolName":"udp","port":6000},
             "remoteLANAddresses":["192.168.1.42"]}
            """, sessionID: id, since: sample)
        XCTAssertTrue(changed.hasDirectUDPCandidatePair)
        XCTAssertEqual(changed.localEndpointAddress, .undisclosed)
        changed.localInterfaceAddresses = ["192.168.1.99", "fd00::1"]
        XCTAssertEqual(changed.localEndpointAddress, .interfaces(["192.168.1.99", "fd00::1"]))
        XCTAssertEqual(changed.remoteEndpointAddress, .interfaces(["192.168.1.42"]))
        XCTAssertEqual(changed.remoteCandidate?.port, 6000)
        let empty = try ConnectionStatistics.sample(json: "{}", sessionID: id, since: sample)
        XCTAssertNil(empty.remoteLANAddresses)
        XCTAssertEqual(empty.remoteEndpointAddress, .undisclosed)
    }

    func testMaskedHostAndPeerReflexiveRowsUseTheirOwnAddressesAndPorts() throws {
        var sample = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"host","protocolName":"UDP","address":"phone.local","port":63606},
             "remoteCandidate":{"candidateType":"prflx","protocolName":"udp","port":61420},
             "remoteLANAddresses":["192.168.1.30","fd00::3","mac.local"]}
            """, sessionID: UUID(), since: nil)
        sample.localInterfaceAddresses = ["192.168.1.22", "10.196.154.192"]
        XCTAssertTrue(sample.hasDirectUDPCandidatePair)
        XCTAssertEqual(sample.localEndpointAddress, .interfaces(["192.168.1.22", "10.196.154.192"]))
        XCTAssertEqual(sample.remoteEndpointAddress, .interfaces(["192.168.1.30", "fd00::3"]))
        XCTAssertTrue(sample.localCandidate?.portLabel?.hasSuffix("63606") == true)
        XCTAssertTrue(sample.remoteCandidate?.portLabel?.hasSuffix("61420") == true)
    }

    func testConfirmedAddressesAreScopedToTheirEndpointAndCurrentSample() throws {
        let id = UUID()
        let report = """
            {"localCandidate":{"candidateType":"host","protocolName":"udp","address":"phone.local","port":61235},
             "remoteCandidate":{"candidateType":"host","protocolName":"udp","address":"192.168.1.32","port":56085}}
            """
        var first = try ConnectionStatistics.sample(json: report, sessionID: id, since: nil)
        first.localInterfaceAddresses = ["192.168.1.22"]
        XCTAssertEqual(first.localEndpointAddress, .interfaces(["192.168.1.22"]))
        XCTAssertEqual(first.remoteEndpointAddress, .selected("192.168.1.32:56085"))

        first.localCandidate?.address = "192.168.1.22"
        XCTAssertEqual(first.localEndpointAddress, .selected("192.168.1.22:61235"))
        XCTAssertEqual(first.remoteEndpointAddress, .selected("192.168.1.32:56085"))

        let next = try ConnectionStatistics.sample(json: report, sessionID: id, since: first)
        XCTAssertEqual(next.localEndpointAddress, .undisclosed)
        XCTAssertEqual(next.remoteEndpointAddress, .selected("192.168.1.32:56085"))
    }

    func testOnlySupportedDirectUDPPairsUsePeerInterfaceReports() throws {
        for (kind, proto) in [("relay", "udp"), ("host", "tcp"), ("unknown", "udp")] {
            let sample = try ConnectionStatistics.sample(json: """
                {"localCandidate":{"candidateType":"host","protocolName":"udp"},
                 "remoteCandidate":{"candidateType":"\(kind)","protocolName":"\(proto)"},
                 "remoteLANAddresses":["192.168.1.30"]}
                """, sessionID: UUID(), since: nil)
            XCTAssertFalse(sample.hasDirectUDPCandidatePair)
            XCTAssertFalse(sample.needsPeerAddressReport)
            XCTAssertEqual(sample.remoteEndpointAddress, .undisclosed)
        }
    }

    func testDetailsRequestsOnePeerReportForMaskedEndpoints() throws {
        let session = UUID()
        func sample(answers: [String]?, localIP: String? = nil, previous: ConnectionStatistics? = nil) throws -> ConnectionStatistics {
            var local: [String: Any] = ["candidateType":"host","protocolName":"udp","port":49887]
            local["address"] = localIP
            var report: [String: Any] = ["localCandidate":local,
                "remoteCandidate":["candidateType":"srflx","protocolName":"udp","address":"2400:4151::2","port":59665]]
            report["remoteLANAddresses"] = answers
            let data = try JSONSerialization.data(withJSONObject: report)
            return try ConnectionStatistics.sample(json: String(decoding: data, as: UTF8.self), sessionID: session, since: previous)
        }
        XCTAssertTrue(try sample(answers:nil).needsPeerAddressReport)
        XCTAssertFalse(try sample(answers:nil, localIP:"2400:2200::1").needsPeerAddressReport)
        let mobile = try sample(answers:[])
        XCTAssertFalse(mobile.needsPeerAddressReport)
        XCTAssertFalse(try sample(answers:["192.168.1.22"]).needsPeerAddressReport)
        XCTAssertTrue(try sample(answers:nil, previous:mobile).needsPeerAddressReport)
    }

    func testPeerSelectedLocalSocketPreservesItsOwnPortThroughNAT() throws {
        let id = UUID()
        let ip = "192.168.1.32"
        let proof: [String: Any] = ["candidateType": "host", "protocolName": "udp", "address": ip, "port": 56085]
        func sample(remotePort: Int, remoteIP: String? = nil, proof: [String: Any]? = nil,
                    previous: ConnectionStatistics? = nil) throws -> ConnectionStatistics {
            var remote: [String: Any] = ["candidateType": "prflx", "protocolName": "udp", "port": remotePort]
            remote["address"] = remoteIP
            var report: [String: Any] = ["localCandidate": ["candidateType": "host", "protocolName": "udp"],
                                         "remoteCandidate": remote, "remoteLANAddresses": [ip]]
            report["peerSelectedLocalCandidate"] = proof
            let data = try JSONSerialization.data(withJSONObject: report)
            return try ConnectionStatistics.sample(json: String(decoding: data, as: UTF8.self), sessionID: id, since: previous)
        }
        let translated = try sample(remotePort: 61420, proof: proof)
        XCTAssertEqual(translated.remoteEndpointAddress, .peerSelectedLocal("192.168.1.32:56085", observedPort: 61420))
        XCTAssertNil(translated.remoteCandidate?.address)
        XCTAssertEqual(try sample(remotePort: 56085, proof: proof).remoteEndpointAddress,
                       .peerSelectedLocal("192.168.1.32:56085", observedPort: nil))
        XCTAssertEqual(try sample(remotePort: 61420, remoteIP: "203.0.113.10", proof: proof).remoteEndpointAddress,
                       .selected("203.0.113.10:61420"))
        XCTAssertEqual(try sample(remotePort: 61420, previous: translated).remoteEndpointAddress, .interfaces([ip]))
        for change in [["protocolName": "tcp"], ["candidateType": "srflx"], ["address": "192.168.1.99"],
                       ["address": "candidate.local"], ["port": 0]] as [[String: Any]] {
            let invalid = proof.merging(change) { _, replacement in replacement }
            let fallback = try sample(remotePort: 61420, proof: invalid)
            XCTAssertNil(fallback.peerSelectedLocalCandidate)
            XCTAssertEqual(fallback.remoteEndpointAddress, .interfaces([ip]))
        }
    }

    func testSignaledCandidatesStayOnTheirOwnSideAndHaveNoSelectedPort() throws {
        var sample = try ConnectionStatistics.sample(json: """
            {"localCandidate":{"candidateType":"srflx","port":56555,
                "signaledAddresses":["192.168.0.9","192.168.0.9","device.local","::","0.0.0.0","fd00::3"]},
             "remoteCandidate":{"candidateType":"prflx","signaledAddresses":["2001:db8::5"]}}
            """, sessionID: UUID(), since: nil)
        XCTAssertEqual(sample.localEndpointAddress, .signaled(["192.168.0.9", "fd00::3"]))
        XCTAssertEqual(sample.remoteEndpointAddress, .signaled(["2001:db8::5"]))
        sample.localInterfaceAddresses = ["192.168.0.3"]
        XCTAssertEqual(sample.localEndpointAddress, .interfaces(["192.168.0.3"]))
        XCTAssertEqual(sample.remoteEndpointAddress, .signaled(["2001:db8::5"]))
    }

    func testCellularPeerObservationAndRouteEstimateHaveDistinctSources() throws {
        let id = UUID()
        let mobileIP = "2400:2200:8c4:9159::1"
        func sample(observation: [String: Any]? = nil, previous: ConnectionStatistics? = nil) throws -> ConnectionStatistics {
            var report: [String: Any] = [
                "localCandidate": ["candidateType":"host", "protocolName":"udp", "port":49887],
                "remoteCandidate": ["candidateType":"srflx", "protocolName":"udp", "address":"2400:4151::2", "port":59665]
            ]
            report["peerObservedLocalCandidate"] = observation
            let data = try JSONSerialization.data(withJSONObject: report)
            return try ConnectionStatistics.sample(json: String(decoding: data, as: UTF8.self), sessionID: id, since: previous)
        }
        let observed: [String: Any] = ["candidateType":"srflx", "protocolName":"udp", "address":mobileIP, "port":49887]
        var verified = try sample(observation: observed)
        XCTAssertEqual(verified.localEndpointAddress, .peerObservedLocal("[\(mobileIP)]:49887", localPort: nil))
        XCTAssertEqual(verified.remoteEndpointAddress, .selected("[2400:4151::2]:59665"))
        let translated = try sample(observation: observed.merging(["port":60000]) { _, new in new })
        XCTAssertEqual(translated.localEndpointAddress, .peerObservedLocal("[\(mobileIP)]:60000", localPort: 49887))
        XCTAssertNil(translated.localCandidate?.address)

        verified.estimatedLocalSource = "2400:2200::2"
        XCTAssertEqual(verified.localEndpointAddress, .peerObservedLocal("[\(mobileIP)]:49887", localPort: nil))
        verified.localCandidate?.address = "10.1.2.3"
        XCTAssertEqual(verified.localEndpointAddress, .selected("10.1.2.3:49887"))

        var next = try sample(previous: verified)
        XCTAssertEqual(next.localEndpointAddress, .undisclosed)
        next.localInterfaceAddresses = [mobileIP, "10.1.2.3"]
        next.estimatedLocalSource = mobileIP
        XCTAssertEqual(next.localEndpointAddress, .routeSource(mobileIP, interfaces: next.localInterfaceAddresses))
        XCTAssertNil(next.localCandidate?.address)
        for change in [["candidateType":"relay"], ["protocolName":"tcp"], ["address":"ff02::1"], ["port":0]] as [[String: Any]] {
            let report = try sample(observation: observed.merging(change) { _, new in new })
            XCTAssertEqual(report.localEndpointAddress, .undisclosed)
        }
    }
}
