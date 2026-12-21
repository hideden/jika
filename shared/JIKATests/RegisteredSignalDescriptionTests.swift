import XCTest
@testable import JIKA

final class RegisteredSignalDescriptionTests: XCTestCase {
    func testCompactPayloadPreservesDescriptionAndShortensRepresentativeSDP() throws {
        let sdp = String(repeating: "a=candidate:123 1 udp 2122260223 192.0.2.10 55000 typ host\r\n", count: 12)
        let description = RegisteredSignalDescription(kind: .offer, id: UUID(),
                                                      issuedAt: Date(timeIntervalSinceReferenceDate: 780_000.125), sdp: sdp)
        let compact = try XCTUnwrap(description.encodedPayload())
        XCTAssertLessThan(compact.count, sdp.utf8.count / 2)
        let decoded = try XCTUnwrap(RegisteredSignalDescription.decodePayload(compact))
        XCTAssertEqual(decoded.kind, .offer)
        XCTAssertEqual(decoded.id, description.id)
        XCTAssertEqual(decoded.issuedAt, description.issuedAt)
        XCTAssertEqual(Array(decoded.sdp.utf8), Array(sdp.utf8))
    }

    func testUncompressedPayloadRetainsRoleAndExactExpiryTimestamp() throws {
        let description = RegisteredSignalDescription(kind: .answer, id: UUID(),
                                                      issuedAt: Date(timeIntervalSinceReferenceDate: -51.125), sdp: "a")
        let compact = try XCTUnwrap(description.encodedPayload())
        XCTAssertEqual(compact.count, 26)
        let decoded = try XCTUnwrap(RegisteredSignalDescription.decodePayload(compact))
        XCTAssertEqual(decoded.kind, .answer)
        XCTAssertEqual(decoded.id, description.id)
        XCTAssertEqual(decoded.issuedAt, description.issuedAt)
        XCTAssertEqual(decoded.sdp, description.sdp)
    }

    func testConnectionRejectionRequiresAnAnswerWithOneKnownReason() throws {
        let description = RegisteredSignalDescription(kind: .answer, id: UUID(), issuedAt: .now, sdp: "",
                                                      connectionRejection: .alreadyConnected)
        let compact = try XCTUnwrap(description.encodedPayload())
        let decoded = try XCTUnwrap(RegisteredSignalDescription.decodePayload(compact))
        XCTAssertEqual(decoded.id, description.id)
        XCTAssertEqual(decoded.kind, .answer)
        XCTAssertEqual(decoded.connectionRejection, .alreadyConnected)
        XCTAssertNil(decoded.rejectionVersions)

        var invalid = compact
        invalid[invalid.startIndex] = 0x18
        XCTAssertNil(RegisteredSignalDescription.decodePayload(invalid))
        invalid[invalid.startIndex] = 0x1d
        XCTAssertNil(RegisteredSignalDescription.decodePayload(invalid))
        invalid = compact
        invalid[invalid.index(before: invalid.endIndex)] = 0xff
        XCTAssertNil(RegisteredSignalDescription.decodePayload(invalid))
        XCTAssertNil(RegisteredSignalDescription.decodePayload(compact + Data([0])))
    }

    func testRejectsInvalidFlagsTimestampAndUTF8() throws {
        let description = RegisteredSignalDescription(kind: .offer, id: UUID(), issuedAt: .now, sdp: "a")
        let compact = try XCTUnwrap(description.encodedPayload())
        XCTAssertNil(RegisteredSignalDescription.decodePayload(Data()))
        XCTAssertNil(RegisteredSignalDescription.decodePayload(compact.dropLast()))

        var reservedFlag = compact
        reservedFlag[0] |= 0x04
        XCTAssertNil(RegisteredSignalDescription.decodePayload(reservedFlag))

        var unsupportedVersion = compact
        unsupportedVersion[0] = 0x20
        XCTAssertNil(RegisteredSignalDescription.decodePayload(unsupportedVersion))

        var invalidTime = compact
        invalidTime.replaceSubrange(17..<25, with: Data(repeating: 0xff, count: 8))
        XCTAssertNil(RegisteredSignalDescription.decodePayload(invalidTime))

        var invalidText = compact
        invalidText[25] = 0xff
        XCTAssertNil(RegisteredSignalDescription.decodePayload(invalidText))
    }

    func testRejectsTruncatedTrailingAndOversizedCompressedData() throws {
        let maximum = 64 * 1024
        let description = RegisteredSignalDescription(kind: .offer, id: UUID(), issuedAt: .now,
                                                      sdp: String(repeating: "a", count: maximum))
        let compact = try XCTUnwrap(description.encodedPayload())
        XCTAssertEqual(RegisteredSignalDescription.decodePayload(compact)?.sdp.utf8.count, maximum)
        XCTAssertNil(RegisteredSignalDescription.decodePayload(compact.dropLast()))
        XCTAssertNil(RegisteredSignalDescription.decodePayload(compact + Data([0])))

        let expanded = Data(repeating: 0x61, count: maximum + 1)
        let oversized = try XCTUnwrap(SignalCompression.compress(expanded))
        XCTAssertNil(RegisteredSignalDescription.decodePayload(compact.prefix(25) + oversized))
    }

    func testNegotiationAttributesRoundTripWithoutChangingTheSDP() throws {
        let sdp = "v=0\r\ns=-\r\nt=0 0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
        let offer = try JIKAProtocolSDP.offer(sdp, supported: [1, 2])
        XCTAssertTrue(offer.contains("t=0 0\r\na=x-jika-supported-protocol-versions:1,2\r\nm=application"))
        XCTAssertEqual(try JIKAProtocolSDP.readOffer(offer).sdp, sdp)
        XCTAssertEqual(try JIKAProtocolSDP.readOffer(offer).supported, [1, 2])
        XCTAssertNil(try JIKAProtocolSDP.readOffer(sdp).supported)
        XCTAssertNil(try JIKAProtocolSDP.readAnswer(sdp).selected)
        let noTrailingNewline = "v=0\ns=-\nt=0 0\nm=audio"
        let answer = try JIKAProtocolSDP.answer(noTrailingNewline, selected: 2)
        XCTAssertEqual(try JIKAProtocolSDP.readAnswer(answer).sdp, noTrailingNewline)
        XCTAssertEqual(try JIKAProtocolSDP.readAnswer(answer).selected, 2)
    }

    func testRegisteredSessionHandoffRoundTripsAndRemainsReadableByEarlierHosts() throws {
        let previous = UUID()
        let sdp = "v=0\r\no=- 12345 1 IN IP4 127.0.0.1\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
        let wire = try JIKAProtocolSDP.registeredOffer(sdp, supported: [1], replacing: previous)
        let current = try JIKAProtocolSDP.readRegisteredOffer(wire)
        XCTAssertEqual(current.replacing, previous)
        XCTAssertTrue(current.supportsHostStop)
        XCTAssertEqual(current.sdp, sdp)
        XCTAssertEqual(current.supported, [1])
        // The v1 reader strips only version negotiation and leaves other SDP attributes for WebRTC.
        let legacy = try JIKAProtocolSDP.readOffer(wire)
        XCTAssertTrue(legacy.sdp.contains("a=x-jika-replaces:" + previous.uuidString))
        XCTAssertEqual(legacy.supported, [1])
        let field = "a=x-jika-replaces:" + previous.uuidString + "\r\n"
        let old = try JIKAProtocolSDP.readRegisteredOffer(field + sdp)
        XCTAssertFalse(old.supportsHostStop)
        XCTAssertEqual(old.replacing, previous)
        let support = "a=x-jika-supports-host-stop\r\n"
        XCTAssertThrowsError(try JIKAProtocolSDP.readRegisteredOffer(field + support + support + sdp))
        XCTAssertThrowsError(try JIKAProtocolSDP.readRegisteredOffer(field + sdp + support))
        XCTAssertFalse(try JIKAProtocolSDP.readRegisteredOffer(JIKAProtocolSDP.registeredOffer(
            sdp, supported: [1], replacing: nil)).supportsHostStop)
        let full = String(repeating: "a", count: JIKAProtocolSDP.maximumSDPBytes - field.utf8.count)
        let limited = try JIKAProtocolSDP.readRegisteredOffer(
            JIKAProtocolSDP.registeredOffer(full, supported: [1], replacing: previous))
        XCTAssertEqual(limited.replacing, previous)
        XCTAssertFalse(limited.supportsHostStop, "The handoff ID takes precedence over the optional reason code")
        XCTAssertEqual(limited.sdp, full)
        XCTAssertThrowsError(try JIKAProtocolSDP.registeredOffer(full + "a", supported: [1], replacing: previous))
        XCTAssertNoThrow(try JIKAProtocolSDP.registeredOffer(full + "a", supported: [1], replacing: nil))
        XCTAssertThrowsError(try JIKAProtocolSDP.readRegisteredOffer(field + field + sdp))
        XCTAssertThrowsError(try JIKAProtocolSDP.readRegisteredOffer(sdp + field))
        XCTAssertThrowsError(try JIKAProtocolSDP.readRegisteredOffer("a=x-jika-replaces:other\r\n" + sdp))
    }

    func testRejectsMalformedNegotiationBeforePassingDescriptionToWebRTC() throws {
        let prefix = "a=x-jika-supported-protocol-versions"
        for field in [prefix, prefix + ":", prefix + ":1,1", prefix + ":0", prefix + ":01",
                      prefix + ":1,a", prefix + ":2,", prefix + ":1\r\n" + prefix + ":2",
                      "a=x-jika-protocol-version:1"] {
            XCTAssertThrowsError(try JIKAProtocolSDP.readOffer("v=0\r\n" + field + "\r\n"))
        }
        let largest = String(repeating: "a", count: JIKAProtocolSDP.maximumSDPBytes)
        XCTAssertEqual(try JIKAProtocolSDP.readOffer(JIKAProtocolSDP.offer(largest, supported: [1])).sdp, largest)
        XCTAssertThrowsError(try JIKAProtocolSDP.readOffer(largest + "a"))
        XCTAssertThrowsError(try JIKAProtocolSDP.offer("v=0\r\n" + prefix + ":1", supported: [1]))
        XCTAssertThrowsError(try JIKAProtocolSDP.readAnswer("v=0\na=x-jika-protocol-version:1,2\n"))
    }
}
