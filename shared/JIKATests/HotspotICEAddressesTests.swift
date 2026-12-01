import XCTest
@testable import JIKA

final class HotspotICEAddressesTests: XCTestCase {
    @MainActor
    func testOnlyTheBoundLocalHostCandidatesAndTheirOriginalPortsAreSignaled() async throws {
        let local = "172.20.10.2"
        let pair = try XCTUnwrap(HotspotICEAddresses(local: local, peer: "172.20.10.1"))
        let wifiAlias = UUID().uuidString.lowercased() + ".local"
        let otherAlias = UUID().uuidString.lowercased() + ".local"
        let sdp = """
        v=0
        o=- 111 222 IN IP4 192.168.1.11
        m=application 45000 UDP/DTLS/SCTP webrtc-datachannel
        c=IN IP4 192.168.1.11
        a=ice-ufrag:secret
        a=fingerprint:sha-256 test
        a=candidate:1 1 udp 200 192.168.1.11 45000 typ host
        a=candidate:2 1 udp 180 \(wifiAlias) 45100 typ host generation 0 network-id 2
        a=candidate:3 1 udp 175 \(otherAlias) 45101 typ host
        a=candidate:4 1 udp 100 203.0.113.14 45200 typ srflx raddr 192.168.1.11 rport 45000
        a=candidate:5 1 tcp 100 \(local) 45500 typ host tcptype passive
        a=candidate:6 1 udp 120 \(local) 45501 typ host
        a=remote-candidates:1 192.168.1.11 45000
        a=end-of-candidates
        """
        let filtered = try await pair.localDescription(sdp) { alias in
            alias == wifiAlias + "." ? local : "192.168.1.11"
        }
        let lines = filtered.components(separatedBy: "\r\n")
        XCTAssertEqual(lines.filter { $0.hasPrefix("a=candidate:") }, [
            "a=candidate:2 1 udp 180 \(local) 45100 typ host",
            "a=candidate:6 1 udp 120 \(local) 45501 typ host"
        ])
        XCTAssertTrue(lines.contains("m=application 45100 UDP/DTLS/SCTP webrtc-datachannel"))
        XCTAssertTrue(lines.contains("c=IN IP4 " + local))
        XCTAssertTrue(lines.contains("a=ice-ufrag:secret"))
        XCTAssertTrue(lines.contains("a=fingerprint:sha-256 test"))
        XCTAssertFalse(filtered.contains(".local") || filtered.contains("192.168.1.11") || filtered.contains("203.0.113.14"))
        let reversed = try XCTUnwrap(HotspotICEAddresses(local: pair.peer, peer: local))
        XCTAssertEqual(try reversed.remoteDescription(filtered), filtered)
        XCTAssertThrowsError(try pair.remoteDescription(filtered))
    }

    @MainActor
    func testVerifiedNumericAddressDoesNotWaitForUnrelatedMDNSQueries() async throws {
        let pair = try XCTUnwrap(HotspotICEAddresses(local: "172.20.10.1", peer: "172.20.10.2"))
        let alias = UUID().uuidString.lowercased() + ".local"
        let sdp = "a=candidate:1 1 udp 100 \(alias) 45000 typ host\r\na=candidate:2 1 udp 100 172.20.10.1 45001 typ host"
        let result = try await pair.localDescription(sdp, firstMatchOnly: true) { _ in
            XCTFail("Queried another interface after a matching host was ready")
            return nil
        }
        XCTAssertTrue(result.contains("172.20.10.1 45001"))
        XCTAssertFalse(result.contains("45000"))
    }

    @MainActor
    func testUnresolvedAliasAndWrongInterfaceCannotProduceACandidate() async throws {
        let pair = try XCTUnwrap(HotspotICEAddresses(local: "172.20.10.1", peer: "172.20.10.2"))
        let alias = UUID().uuidString + ".local"
        let candidate = "a=candidate:a 1 udp 100 " + alias + " 45200 typ host"
        for resolved in [nil, "10.0.0.2"] as [String?] {
            do {
                _ = try await pair.localDescription(candidate) { _ in resolved }
                XCTFail("Mapped an unverified ICE port onto the hotspot address")
            } catch {}
        }
        XCTAssertThrowsError(try pair.remoteDescription(candidate))
        XCTAssertThrowsError(try pair.remoteDescription("a=candidate:a 1 udp 100 172.20.10.2 45200 typ relay"))
    }

    func testIPv6EndpointsAreComparedAsAddresses() throws {
        let pair = try XCTUnwrap(HotspotICEAddresses(local: "fd00:1::1", peer: "fd00:1::2"))
        let sdp = "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\na=candidate:1 1 udp 100 fd00:1:0:0:0:0:0:2 51000 typ host"
        let result = try pair.remoteDescription(sdp)
        XCTAssertTrue(result.contains("c=IN IP6 fd00:1::2\r\n"))
        XCTAssertTrue(result.contains("100 fd00:1::2 51000 typ host"))
        XCTAssertNil(HotspotICEAddresses(local: "0.0.0.0", peer: "172.20.10.2"))
        XCTAssertNil(HotspotICEAddresses(local: "172.20.10.1", peer: "fd00:1::2"))
    }
}
