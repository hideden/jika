import CryptoKit
import XCTest
@testable import JIKA

final class GuestIdentityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    func testRoundTripProducesMatchingComparisonCodeAndConsumesTokens() throws {
        let host = try GuestIdentity.Host(now: now)
        let invitation = try GuestIdentity.readInvitation(host.invitation.token, now: now)
        XCTAssertEqual(invitation.id, host.invitation.id)
        XCTAssertEqual(invitation.expiresAt, now.addingTimeInterval(GuestIdentity.invitationLifetime))
        XCTAssertNotEqual(invitation.id, try GuestIdentity.Host(now: now).invitation.id)
        let viewer = try GuestIdentity.Viewer(invitation: invitation, now: now)
        XCTAssertNil(viewer.comparisonCode)

        let offerSDP = "v=0\r\nprivate-offer-description\r\n"
        let answerSDP = "v=0\r\nprivate-answer-description\r\n"
        let offerToken = try viewer.makeOffer(sdp: offerSDP, requiresComparison: true, now: now)
        XCTAssertNil(try wire(in: offerToken).range(of: Data(offerSDP.utf8)))
        let offer = try host.readOffer(offerToken, now: now)
        XCTAssertEqual(offer.sdp, offerSDP)
        XCTAssertTrue(offer.requiresComparison)
        XCTAssertEqual(offer.comparisonCode, viewer.comparisonCode)
        XCTAssertNotNil(offer.comparisonCode.range(of: "^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){2}$",
                                                  options: .regularExpression))

        XCTAssertThrowsError(try viewer.makeOffer(sdp: offerSDP, now: now))
        XCTAssertThrowsError(try host.readOffer(offerToken, now: now))
        let answerToken = try host.makeAnswer(sdp: answerSDP, requiresComparison: true, now: now)
        XCTAssertNil(try wire(in: answerToken).range(of: Data(answerSDP.utf8)))
        XCTAssertEqual(try viewer.readAnswer(answerToken, now: now), answerSDP)
        XCTAssertTrue(viewer.hostRequiresComparison)
        XCTAssertThrowsError(try host.makeAnswer(sdp: answerSDP, now: now))
        XCTAssertThrowsError(try viewer.readAnswer(answerToken, now: now))
    }

    @MainActor
    func testInvitationValidatesSignatureAndClock() throws {
        let host = try GuestIdentity.Host(now: now)
        let token = host.invitation.token
        let tampered = try mutate(token, offset: -1)
        XCTAssertThrowsError(try GuestIdentity.readInvitation(tampered, now: now)) {
            XCTAssertEqual($0 as? GuestIdentity.Failure, .invalidInvitation)
        }
        XCTAssertNoThrow(try GuestIdentity.readInvitation(token, now: now.addingTimeInterval(-30)))
        XCTAssertThrowsError(try GuestIdentity.readInvitation(token, now: now.addingTimeInterval(-31))) {
            XCTAssertEqual($0 as? GuestIdentity.Failure, .expired)
        }
        XCTAssertThrowsError(try GuestIdentity.readInvitation(token, now: host.invitation.expiresAt)) {
            XCTAssertEqual($0 as? GuestIdentity.Failure, .expired)
        }
    }

    @MainActor
    func testOtherRecipientsAndTamperedTokensCannotConsumePendingExchange() throws {
        let host = try GuestIdentity.Host(now: now)
        let otherHost = try GuestIdentity.Host(now: now)
        let viewer = try GuestIdentity.Viewer(invitation: host.invitation, now: now)
        let otherViewer = try GuestIdentity.Viewer(invitation: host.invitation, now: now)
        let otherHostViewer = try GuestIdentity.Viewer(invitation: otherHost.invitation, now: now)
        let offer = try viewer.makeOffer(sdp: "offer", now: now)
        _ = try otherViewer.makeOffer(sdp: "offer", now: now)
        XCTAssertNotEqual(viewer.comparisonCode, otherViewer.comparisonCode)

        XCTAssertThrowsError(try otherHost.readOffer(offer, now: now))
        for offset in [0, 64, -1] {
            let tampered = try mutate(offer, offset: offset)
            XCTAssertThrowsError(try host.readOffer(tampered, now: now)) {
                XCTAssertEqual($0 as? GuestIdentity.Failure, .invalidMessage)
            }
        }
        XCTAssertEqual(try host.readOffer(offer, now: now).comparisonCode, viewer.comparisonCode)
        let otherHostOffer = try otherHostViewer.makeOffer(sdp: "offer", now: now)
        _ = try otherHost.readOffer(otherHostOffer, now: now)
        let answer = try host.makeAnswer(sdp: "answer", now: now)
        let otherHostAnswer = try otherHost.makeAnswer(sdp: "answer", now: now)

        XCTAssertThrowsError(try otherViewer.readAnswer(answer, now: now))
        XCTAssertThrowsError(try viewer.readAnswer(offer, now: now))
        XCTAssertThrowsError(try viewer.readAnswer(otherHostAnswer, now: now))
        let tampered = try mutate(answer, offset: -1)
        XCTAssertThrowsError(try viewer.readAnswer(tampered, now: now))
        XCTAssertEqual(try viewer.readAnswer(answer, now: now), "answer")
        XCTAssertEqual(try otherHostViewer.readAnswer(otherHostAnswer, now: now), "answer")
    }

    @MainActor
    func testExpiryDiscardsPendingKeysAndCancellationClearsComparisonCode() throws {
        let host = try GuestIdentity.Host(now: now)
        let viewer = try GuestIdentity.Viewer(invitation: host.invitation, now: now)
        let offer = try viewer.makeOffer(sdp: "offer", now: now)
        _ = try host.readOffer(offer, now: now)
        let answer = try host.makeAnswer(sdp: "answer", now: now)
        XCTAssertThrowsError(try viewer.readAnswer(answer, now: host.invitation.expiresAt)) {
            XCTAssertEqual($0 as? GuestIdentity.Failure, .expired)
        }
        XCTAssertNil(viewer.comparisonCode)
        XCTAssertThrowsError(try viewer.readAnswer(answer, now: now)) {
            XCTAssertEqual($0 as? GuestIdentity.Failure, .wrongPhase)
        }

        let cancelledHost = try GuestIdentity.Host(now: now)
        let cancelledViewer = try GuestIdentity.Viewer(invitation: cancelledHost.invitation, now: now)
        let cancelledOffer = try cancelledViewer.makeOffer(sdp: "offer", now: now)
        cancelledHost.invalidate()
        cancelledViewer.invalidate()
        XCTAssertNil(cancelledViewer.comparisonCode)
        XCTAssertThrowsError(try cancelledHost.readOffer(cancelledOffer, now: now))
        XCTAssertThrowsError(try cancelledViewer.makeOffer(sdp: "offer", now: now))
    }

    @MainActor
    func testSDPAndWireSizeLimitsKeepExchangeRetryable() throws {
        let host = try GuestIdentity.Host(now: now)
        let viewer = try GuestIdentity.Viewer(invitation: host.invitation, now: now)
        let maximumSDP = String(repeating: "x", count: 64 * 1024)
        XCTAssertThrowsError(try viewer.makeOffer(sdp: maximumSDP + "x", now: now))
        XCTAssertThrowsError(try viewer.makeOffer(sdp: "offer\0", now: now))
        XCTAssertThrowsError(try host.readOffer(SignalQR.Kind.guestOffer.prefix + String(repeating: "A", count: 192 * 1024), now: now))
        let offer = try viewer.makeOffer(sdp: maximumSDP, now: now)
        XCTAssertEqual(try host.readOffer(offer, now: now).sdp, maximumSDP)
        XCTAssertThrowsError(try host.makeAnswer(sdp: "", now: now))
        let answer = try host.makeAnswer(sdp: maximumSDP, now: now)
        XCTAssertEqual(try viewer.readAnswer(answer, now: now), maximumSDP)
    }

    func testDeflateRejectsOversizedTruncatedAndTrailingData() throws {
        let source = Data(repeating: 65, count: 64 * 1024)
        let compressed = try XCTUnwrap(SignalCompression.compress(source))
        XCTAssertLessThan(compressed.count, source.count)
        XCTAssertEqual(SignalCompression.decompress(compressed, maximumOutputBytes: source.count), source)
        XCTAssertNil(SignalCompression.decompress(compressed, maximumOutputBytes: source.count - 1))
        XCTAssertNil(SignalCompression.decompress(compressed.dropLast(), maximumOutputBytes: source.count))
        XCTAssertNil(SignalCompression.decompress(compressed + Data([0]), maximumOutputBytes: source.count))
        XCTAssertNil(SignalCompression.compress(Data([1, 2, 3])))
    }

    @MainActor
    func testManualAnswerBindsToOriginalOfferAndProducesMatchingComparisonCodes() throws {
        let viewer = try GuestIdentity.ManualViewer(now: now)
        let offerSDP = "v=0\r\na=ice-ufrag:original\r\n"
        let offer = try viewer.makeOffer(sdp: offerSDP, now: now)
        XCTAssertThrowsError(try GuestIdentity.ManualHost(offer: mutate(offer, offset: -1), now: now))
        let host = try GuestIdentity.ManualHost(offer: offer, now: now)
        XCTAssertEqual(host.offerSDP, offerSDP)

        let other = try GuestIdentity.ManualViewer(now: now)
        let otherOffer = try other.makeOffer(sdp: offerSDP, now: now)
        let otherHost = try GuestIdentity.ManualHost(offer: otherOffer, now: now)
        let answerSDP = "v=0\r\na=ice-ufrag:private-answer\r\n"
        let foreignAnswer = try otherHost.makeAnswer(sdp: answerSDP, now: now)
        XCTAssertThrowsError(try viewer.readAnswer(foreignAnswer, now: now))

        let answer = try host.makeAnswer(sdp: answerSDP, now: now)
        XCTAssertThrowsError(try viewer.readAnswer(mutate(answer, offset: -1), now: now))
        XCTAssertEqual(try viewer.readAnswer(answer, now: now), answerSDP)
        let comparison = try XCTUnwrap(viewer.comparisonCode)
        XCTAssertEqual(host.comparisonCode, comparison)
        XCTAssertNotNil(comparison.range(of: "^[0-9A-HJKMNP-TV-Z]{4}(-[0-9A-HJKMNP-TV-Z]{4}){2}$",
                                         options: .regularExpression))
        XCTAssertThrowsError(try viewer.readAnswer(answer, now: now))
        XCTAssertThrowsError(try host.makeAnswer(sdp: answerSDP, now: now))
    }

    @MainActor
    func testManualExchangeExpiresAtOfferDeadline() throws {
        let viewer = try GuestIdentity.ManualViewer(now: now)
        let offer = try viewer.makeOffer(sdp: "offer", now: now)
        let beforeExpiry = now.addingTimeInterval(GuestIdentity.invitationLifetime - 1)
        let expiry = now.addingTimeInterval(GuestIdentity.invitationLifetime)
        let host = try GuestIdentity.ManualHost(offer: offer, now: beforeExpiry)
        let answer = try host.makeAnswer(sdp: "answer", now: beforeExpiry)
        XCTAssertThrowsError(try GuestIdentity.ManualHost(offer: offer, now: expiry))
        XCTAssertThrowsError(try viewer.readAnswer(answer, now: expiry))
    }

    @MainActor
    func testManualOfferNegotiatesOnlyAuthenticatedVersionsAndAcceptsLegacyFormat() throws {
        let sdp = "v=0\r\ns=-\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
        let signing = Curve25519.Signing.PrivateKey()
        let agreement = Curve25519.KeyAgreement.PrivateKey()
        let time = UInt64(now.timeIntervalSince1970)
        let header = withUnsafeBytes(of: time.bigEndian) { Data($0.suffix(5)) }
            + signing.publicKey.rawRepresentation + agreement.publicKey.rawRepresentation
        func signedOffer(_ description: String) throws -> String {
            let body = header + Data([1]) + Data(description.utf8)
            let signature = try signing.signature(for: Data("JIKA/manual-guest/v1/offer".utf8) + body)
            let base64 = (body + signature).base64EncodedString()
            return "JMO1." + base64.replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        for description in [sdp, try JIKAProtocolSDP.offer(sdp, supported: [2, 1])] {
            let offer = try signedOffer(description)
            let host = try GuestIdentity.ManualHost(offer: offer, now: now)
            XCTAssertEqual(host.offerSDP, sdp)
            let answer = try wire(in: host.makeAnswer(sdp: sdp, now: now))
            let digest = Data(SHA256.hash(data: try wire(in: offer)))
            let info = Data("JIKA/manual-guest/v1/answer".utf8) + digest + answer.prefix(64) + header.suffix(64)
            var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: ConnectionSignaling.cipherSuite,
                                                info: info, encapsulatedKey: answer.subdata(in: 128..<160))
            let payload = try recipient.open(answer.dropFirst(160))
            let encoded = payload.dropFirst()
            let plain = payload.first == 3 ? SignalCompression.decompress(encoded, maximumOutputBytes: 1024) : encoded
            let answerBytes = try XCTUnwrap(plain)
            let answerText = try XCTUnwrap(String(data: answerBytes, encoding: .utf8))
            let selected = try JIKAProtocolSDP.readAnswer(answerText)
            XCTAssertEqual(selected.selected, 1)
            XCTAssertEqual(selected.sdp, sdp)
        }
        let incompatible = try signedOffer(JIKAProtocolSDP.offer(sdp, supported: [2]))
        XCTAssertThrowsError(try GuestIdentity.ManualHost(offer: incompatible, now: now)) {
            XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .updateLocal)
        }
        XCTAssertThrowsError(try GuestIdentity.ManualHost(offer: mutate(incompatible, offset: -1), now: now)) {
            XCTAssertEqual($0 as? GuestIdentity.Failure, .invalidMessage)
        }
    }

    private func mutate(_ token: String, offset: Int) throws -> String {
        var payload = try wire(in: token)
        payload[offset < 0 ? payload.count + offset : offset] ^= 1
        let prefix = token.prefix(while: { $0 != "." }) + "."
        let encoded = payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return prefix + encoded
    }

    private func wire(in token: String) throws -> Data {
        let payload = token.drop(while: { $0 != "." }).dropFirst()
        let padding = String(repeating: "=", count: (4 - payload.count % 4) % 4)
        let standard = payload.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + padding
        return try XCTUnwrap(Data(base64Encoded: standard))
    }
}
