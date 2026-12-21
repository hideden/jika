import XCTest
@testable import JIKA

@MainActor
final class RecentConnectionRoutesTests: XCTestCase {
    func testTenMinutesStartAtDisconnectAndHintsAreScoped() throws {
        var time = ContinuousClock.now
        var network: Int? = 41
        let cache = RecentConnectionRoutes(now: { time }, network: { network })
        let peer = UUID(), first = UUID()
        func connected(_ id: UUID) {
            cache.connected(registration: peer, outgoing: true, id: id, route: .apns,
                            pair: "UDP · host ↔ host", failedLocal: .sameNetwork, supportsFullRetry: true, endpoint: nil)
        }
        connected(first)
        time += .seconds(3600)
        XCTAssertNil(cache.hint(registration: peer, outgoing: true))
        XCTAssertNil(cache.hint(registration: peer, outgoing: false, replacing: first))
        XCTAssertNil(cache.hint(registration: UUID(), outgoing: true, replacing: first))
        XCTAssertNotNil(cache.hint(registration: peer, outgoing: true, replacing: first))
        cache.disconnected(registration: peer, outgoing: true, id: first)
        time += .seconds(599)
        let hint = try XCTUnwrap(cache.hint(registration: peer, outgoing: true))
        XCTAssertEqual(hint.route, .apns)
        XCTAssertEqual(hint.failedLocal, .sameNetwork)
        XCTAssertEqual(hint.reducedPath, .host)
        time += .seconds(1)
        XCTAssertNil(cache.hint(registration: peer, outgoing: true))
        connected(first)
        network = 42
        XCTAssertNil(cache.hint(registration: peer, outgoing: true, replacing: first))
        network = 41
        XCTAssertNil(cache.hint(registration: peer, outgoing: true, replacing: first))
        connected(first)
        network = nil
        XCTAssertNil(cache.hint(registration: peer, outgoing: true, replacing: first))
    }

    func testOnlyConfirmedHostPairsCanOmitSTUNAndStaleDisconnectIsIgnored() throws {
        let cache = RecentConnectionRoutes(network: { 1 })
        let peer = UUID(), first = UUID(), second = UUID()
        cache.connected(registration: peer, outgoing: false, id: first, route: .icloud,
                        pair: "UDP · host ↔ host", failedLocal: nil, supportsFullRetry: false, endpoint: nil)
        XCTAssertNil(try XCTUnwrap(cache.hint(registration: peer, outgoing: false, replacing: first)).reducedPath)
        cache.connected(registration: peer, outgoing: false, id: second, route: .icloud,
                        pair: "UDP · srflx ↔ host", failedLocal: nil, supportsFullRetry: true, endpoint: nil)
        cache.disconnected(registration: peer, outgoing: false, id: first)
        XCTAssertNil(cache.hint(registration: peer, outgoing: false))
        XCTAssertNil(cache.hint(registration: peer, outgoing: false, replacing: first))
        let newest = try XCTUnwrap(cache.hint(registration: peer, outgoing: false, replacing: second))
        XCTAssertEqual(newest.localType, "srflx")
        XCTAssertNil(newest.reducedPath)

        for kind in ["srflx", "prflx"] {
            cache.connected(registration: peer, outgoing: false, id: second, route: .apns,
                            pair: "UDP · \(kind) ↔ \(kind)", failedLocal: nil, supportsFullRetry: true, endpoint: nil)
            let hint = try XCTUnwrap(cache.hint(registration: peer, outgoing: false, replacing: second))
            XCTAssertEqual(hint.reducedPath, kind == "srflx" ? .srflx : nil)
        }
    }

    func testResumeCapabilityIsOptionalUnambiguousAndStrippedBeforeWebRTC() throws {
        let sdp = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
        XCTAssertFalse(try JIKAProtocolSDP.readResume(sdp).supported)
        for path: JIKAProtocolSDP.ResumePath? in [nil, .host, .srflx] {
            let wire = try JIKAProtocolSDP.advertisingResume(sdp, path: path)
            let decoded = try JIKAProtocolSDP.readResume(wire)
            XCTAssertTrue(decoded.supported)
            XCTAssertEqual(decoded.path, path)
            XCTAssertEqual(decoded.sdp, sdp)
            XCTAssertThrowsError(try JIKAProtocolSDP.readResume("a=x-jika-resume:1\r\n" + wire))
        }
        XCTAssertThrowsError(try JIKAProtocolSDP.readResume("a=x-jika-resume:1 relay\r\n" + sdp))
        XCTAssertThrowsError(try JIKAProtocolSDP.readResume(sdp + "a=x-jika-resume:1\r\n"))
    }
}
