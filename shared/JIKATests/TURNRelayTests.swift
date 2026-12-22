import XCTest
@testable import JIKA

final class TURNRelayTests: XCTestCase {
    private let sdp = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=ice-ufrag:test\r\n"

    func testTURNURLsAreBoundedAndDoNotAllowOtherWebRTCSchemesOrEmbeddedCredentials() throws {
        let good = ["turn:example.org", "turn:192.0.2.1:3478?transport=udp", "turn:[2001:db8::1]:3478",
                    "turn:localhost:80?transport=tcp", "turns:relay.example.org:443?transport=tcp", "turns:example.org"]
        try TURNServer.validateURLs(good)
        for bad in ["", "stun:example.org", "https://example.org", "turn://example.org", "turn:host/path",
                    "turn:user:secret@host", "turn:host:0", "turn:host:99999", "turn:host:", "turn:host:+1",
                    "turn:", "turn:host?transport=http", "turn:host?transport=tcp&secret=a", "turn:host?transport=tcp?",
                    "turns:host?transport=udp", "turn:host#test", "turn:[2001:db8::1]suffix", "turn:2001:db8::1",
                    "turn:[::1%en0]", "turn:bad..host", "turn:-foo", "turn:999.9.9.9", "turn:host\r\na=bad",
                    "turn:" + String(repeating: "x", count: 64) + ".org"] {
            XCTAssertThrowsError(try TURNServer.validateURLs([bad]), bad)
        }
        XCTAssertThrowsError(try TURNServer.validateURLs([]))
        XCTAssertThrowsError(try TURNServer.validateURLs([good[0], good[0]]))
        XCTAssertThrowsError(try TURNServer.validateURLs((1...9).map { "turn:host\($0)" }))
        for field in ["", "   ", "foo\nbar", "a\u{0}b", String(repeating: "x", count: 257)] {
            XCTAssertThrowsError(try TURNServer(urls: good, username: field, credential: "pass").validated())
            XCTAssertThrowsError(try TURNServer(urls: good, username: "user", credential: field).validated())
        }
    }

    func testCapabilityIsSeparateFromRelayAndCompatibleWithVersionAndResumeMarkers() throws {
        XCTAssertNil(try JIKAProtocolSDP.readTURN(sdp).mode)
        let resume = try JIKAProtocolSDP.advertisingResume(sdp, path: nil)
        for mode in [JIKAProtocolSDP.TURNMode.available, .relay] {
            let marked = try JIKAProtocolSDP.addingTURN(mode, to: resume)
            let previous = UUID()
            let sealed = try JIKAProtocolSDP.registeredOffer(marked, supported: [1], replacing: previous)
            let offer = try JIKAProtocolSDP.readRegisteredOffer(sealed)
            XCTAssertEqual(offer.replacing, previous)
            XCTAssertEqual(offer.supported, [1])
            let decoded = try JIKAProtocolSDP.readTURN(offer.sdp)
            XCTAssertEqual(decoded.mode, mode)
            XCTAssertEqual(decoded.sdp, resume)
            XCTAssertEqual(try JIKAProtocolSDP.readResume(decoded.sdp).sdp, sdp)
            XCTAssertThrowsError(try JIKAProtocolSDP.addingTURN(mode, to: marked))
        }
        for bad in ["a=x-jika-turn:1\r\na=x-jika-turn:1 relay\r\n" + sdp, sdp + "a=x-jika-turn:1\r\n",
                    "a=x-jika-turn:2\r\n" + sdp, "a=x-jika-turn:1 other\r\n" + sdp,
                    "a=x-jika-turn:1 relay\r\n", "a=x-jika-turn\r\n" + sdp] {
            XCTAssertThrowsError(try JIKAProtocolSDP.readTURN(bad))
        }
    }

    func testRejectUnexpectedOrInvalidCredentialReplies() throws {
        let server = TURNServer(urls: ["turn:relay.example.org"], username: "tmp", credential: "secret")
        let body = try TURNFallback.reply(for: server)
        XCTAssertEqual(try TURNFallback.readReply(body), .connect(server))
        XCTAssertEqual(try TURNFallback.readReply(TURNFallback.reply(for: nil)), .connect(nil))
        let bad = TURNServer(urls: ["stun:stun.example.org"], username: "tmp", credential: "secret")
        let badJSON = try JSONEncoder().encode(bad).base64EncodedString()
        for value in [sdp, TURNFallback.requestBody, TURNFallback.failureBody, body + "\r\n", body + String(repeating: "A", count: 2000),
                      "JIKA-TURN/1 credentials " + badJSON, "JIKA-TURN/1 credentials {}", "JIKA-TURN/1 host any"] {
            XCTAssertThrowsError(try TURNFallback.readReply(value))
        }
    }
}
