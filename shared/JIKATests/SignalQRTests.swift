import CryptoKit
import XCTest
@testable import JIKA

final class SignalQRTests: XCTestCase {
    private func token(bytes: Int, fill: UInt8 = 42) -> String {
        "PLS1." + Data(repeating: fill, count: bytes).base64EncodedString()
    }

    private func corruptChunk(_ frame: String) throws -> String {
        let separator = try XCTUnwrap(frame.lastIndex(of: ":"))
        let first = frame.index(after: separator)
        return String(frame[...separator]) + (frame[first] == "A" ? "B" : "A") + frame[frame.index(after: first)...]
    }

    func testOutOfOrderPartsAndRepeatedCameraFrames() throws {
        let value = token(bytes: 1030)
        let frames = try SignalQR.frames(for: value, kind: .offer)
        XCTAssertGreaterThan(frames.count, 2)
        var receiver = SignalQR.Assembler(kind: .offer)
        for (offset, frame) in frames.reversed().enumerated() {
            let result = try receiver.add(frame)
            XCTAssertEqual(result, offset == frames.count - 1 ? value : nil)
            XCTAssertNil(try receiver.add(frame))
            XCTAssertEqual(receiver.receivedCount, offset + 1)
            XCTAssertEqual(receiver.totalCount, frames.count)
        }
    }

    func testSinglePartAndMaximumToken() throws {
        let maximumWireBytes = (192 * 1024 - 5) / 4 * 3
        for size in [113, maximumWireBytes] {
            let value = token(bytes: size)
            let frames = try SignalQR.frames(for: value, kind: .answer)
            if size == 113 { XCTAssertEqual(frames.count, 1) }
            var receiver = SignalQR.Assembler(kind: .answer)
            var result: String?
            for frame in frames {
                XCTAssertLessThanOrEqual(frame.utf8.count, 510)
                result = try receiver.add(frame)
            }
            XCTAssertTrue(value == result)
        }
        XCTAssertThrowsError(try SignalQR.frames(for: token(bytes: maximumWireBytes + 1), kind: .offer))
        XCTAssertThrowsError(try SignalQR.frames(for: "PLK1.key", kind: .offer))
        XCTAssertThrowsError(try SignalQR.frames(for: "PLS1.invalid!", kind: .offer))
    }

    func testRejectsAnotherTransferAndKindWithoutLosingProgress() throws {
        let value = token(bytes: 451)
        let offer = try SignalQR.frames(for: value, kind: .offer)
        let other = try SignalQR.frames(for: token(bytes: 451, fill: 43), kind: .offer)
        let answer = try SignalQR.frames(for: value, kind: .answer)
        XCTAssertEqual(offer.count, 2)
        var receiver = SignalQR.Assembler(kind: .offer)
        XCTAssertNil(try receiver.add(offer[1]))
        XCTAssertThrowsError(try receiver.add(other[0]))
        XCTAssertThrowsError(try receiver.add(answer[0]))
        XCTAssertThrowsError(try receiver.add("https://example.com/"))
        XCTAssertEqual(receiver.receivedCount, 1)
        XCTAssertEqual(try receiver.add(offer[0]), value)
    }

    func testCorruptPartsClearProgressAndCanBeRescanned() throws {
        let value = token(bytes: 451)
        let frames = try SignalQR.frames(for: value, kind: .answer)
        var receiver = SignalQR.Assembler(kind: .answer)
        XCTAssertNil(try receiver.add(frames[0]))
        XCTAssertThrowsError(try receiver.add(corruptChunk(frames[0])))
        XCTAssertEqual(receiver.receivedCount, 0)
        XCTAssertNil(try receiver.add(corruptChunk(frames[0])))
        XCTAssertThrowsError(try receiver.add(frames[1]))
        XCTAssertEqual(receiver.totalCount, 0)
        XCTAssertNil(try receiver.add(frames[0]))
        XCTAssertEqual(try receiver.add(frames[1]), value)
    }

    func testImpossiblePartSizesAndIndicesAreRejectedBeforeCollection() throws {
        var receiver = SignalQR.Assembler(kind: .offer)
        let id = String(repeating: "a", count: 24)
        for invalid in ["0:1:A", "2:1:A", "1:10000:A", "1:2:A", "1:1:", "1:1:🌈",
                        "1:1:" + String(repeating: "A", count: 449)] {
            XCTAssertThrowsError(try receiver.add("JIKA1:offer:\(id):" + invalid))
            XCTAssertEqual(receiver.receivedCount, 0)
        }
    }

    func testGuestSingleAndMultipartFramesKeepTransferAndKindIsolation() throws {
        let kind = SignalQR.Kind.guestOffer
        let small = kind.prefix + String(repeating: "A", count: 704)
        let large = kind.prefix + String(repeating: "B", count: 1_800)
        XCTAssertEqual(try SignalQR.frames(for: small, kind: kind), [small])
        var receiver = SignalQR.Assembler(kind: kind)
        XCTAssertEqual(try receiver.add(small), small)
        XCTAssertNil(try receiver.add(small))
        XCTAssertEqual(receiver.receivedCount, 1)

        let frames = try SignalQR.frames(for: large, kind: kind)
        XCTAssertEqual(frames.count, 3)
        receiver = SignalQR.Assembler(kind: kind)
        XCTAssertNil(try receiver.add(frames[2]))
        XCTAssertThrowsError(try receiver.add(small))
        XCTAssertThrowsError(try receiver.add(SignalQR.Kind.guestAnswer.prefix + "AAAA"))
        XCTAssertNil(try receiver.add(frames[0]))
        XCTAssertEqual(try receiver.add(frames[1]), large)
    }

    @MainActor
    func testAuthenticatedOfferAndAnswerThroughQR() throws {
        func identity() throws -> PairingIdentity {
            let name = "JIKA.qr.test." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        }
        func transfer(_ token: String, kind: SignalQR.Kind) throws -> String {
            var receiver = SignalQR.Assembler(kind: kind)
            let frames = try SignalQR.frames(for: token, kind: kind)
            return try XCTUnwrap(frames.reversed().compactMap { try receiver.add($0) }.first)
        }
        let phone = try identity()
        let mac = try identity()
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)
        let offerSDP = String(repeating: "offer candidates\r\n", count: 80)
        let answerSDP = String(repeating: "answer candidates\r\n", count: 80)
        let offer = try phone.makeOffer(sdp: offerSDP)
        let scannedOffer = try transfer(offer.token, kind: .offer)
        let received = try mac.readOffer(scannedOffer)
        XCTAssertEqual(received.sdp, offerSDP)
        XCTAssertThrowsError(try mac.readOffer(scannedOffer))
        let answer = try mac.makeAnswer(sdp: answerSDP, for: received.id)
        let scannedAnswer = try transfer(answer, kind: .answer)
        XCTAssertEqual(try phone.readAnswer(scannedAnswer, for: offer.id), answerSDP)
    }
}
