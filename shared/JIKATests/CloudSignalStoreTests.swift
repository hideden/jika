import CloudKit
import XCTest
@testable import JIKA

@MainActor
final class CloudSignalStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func sealed(_ byte: UInt8) -> String {
        "PLS1." + Data(repeating: byte, count: 128).base64EncodedString()
    }

    func testRetryAnswerAndCleanupCannotOverwriteNextOffer() throws {
        typealias Change = PrivateCloudSignalStore.Change
        let record = CKRecord(recordType: "JikaSignal")
        let first = CloudSignal(id: UUID(), offer: sealed(1), expiresAt: now.addingTimeInterval(299))
        let next = CloudSignal(id: UUID(), offer: sealed(2), expiresAt: now.addingTimeInterval(300))

        XCTAssertTrue(try Change.offer(first).apply(to: record, now: now))
        XCTAssertTrue(try Change.answer(first.id, sealed(3)).apply(to: record, now: now))
        XCTAssertFalse(try Change.offer(first).apply(to: record, now: now))
        XCTAssertFalse(try Change.answer(first.id, sealed(3)).apply(to: record, now: now))
        XCTAssertEqual(try PrivateCloudSignalStore.signal(from: record, now: now)?.answer, sealed(3))
        XCTAssertThrowsError(try Change.answer(first.id, sealed(4)).apply(to: record, now: now))

        XCTAssertTrue(try Change.offer(next).apply(to: record, now: now))
        XCTAssertFalse(try Change.clear(first.id).apply(to: record, now: now))
        XCTAssertThrowsError(try Change.offer(first).apply(to: record, now: now))
        XCTAssertThrowsError(try Change.answer(first.id, sealed(3)).apply(to: record, now: now))
        XCTAssertEqual(try PrivateCloudSignalStore.signal(from: record, now: now), next)
        XCTAssertTrue(try Change.clear(next.id).apply(to: record, now: now))
        XCTAssertNil(record["offer"])
        XCTAssertNil(record["answer"])
        XCTAssertNil(try PrivateCloudSignalStore.signal(from: record, now: now))
        XCTAssertFalse(try Change.clear(next.id).apply(to: record, now: now))
        XCTAssertThrowsError(try Change.offer(next).apply(to: record, now: now))
        XCTAssertThrowsError(try Change.offer(first).apply(to: record, now: now))
    }

    func testOfferFromAClockThatRanAheadIsSkippedAndReplacedByTheNextOffer() throws {
        typealias Change = PrivateCloudSignalStore.Change
        let record = CKRecord(recordType: "JikaSignal")
        let ahead = now.addingTimeInterval(3 * 24 * 60 * 60)
        let stale = CloudSignal(id: UUID(), offer: sealed(1), expiresAt: ahead)
        let next = CloudSignal(id: UUID(), offer: sealed(2), expiresAt: now.addingTimeInterval(300))

        XCTAssertTrue(try Change.offer(stale).apply(to: record, now: ahead.addingTimeInterval(-300)))
        XCTAssertNil(try PrivateCloudSignalStore.signal(from: record, now: now))
        XCTAssertEqual(record["attempt"] as? String, stale.id.uuidString)
        XCTAssertTrue(try Change.offer(next).apply(to: record, now: now))
        XCTAssertEqual(try PrivateCloudSignalStore.signal(from: record, now: now), next)
    }

    func testTombstoneFromAClockThatRanAheadDoesNotBlockTheNextOffer() throws {
        typealias Change = PrivateCloudSignalStore.Change
        let record = CKRecord(recordType: "JikaSignal")
        let ahead = now.addingTimeInterval(3 * 24 * 60 * 60)
        let stale = CloudSignal(id: UUID(), offer: sealed(1), expiresAt: ahead)
        let next = CloudSignal(id: UUID(), offer: sealed(2), expiresAt: now.addingTimeInterval(300))

        XCTAssertTrue(try Change.offer(stale).apply(to: record, now: ahead.addingTimeInterval(-300)))
        XCTAssertTrue(try Change.clear(stale.id).apply(to: record, now: ahead.addingTimeInterval(-300)))
        XCTAssertEqual(record["expiresAt"] as? Date, ahead)
        XCTAssertNil(try PrivateCloudSignalStore.signal(from: record, now: now))
        XCTAssertTrue(try Change.offer(next).apply(to: record, now: now))
        XCTAssertEqual(try PrivateCloudSignalStore.signal(from: record, now: now), next)
    }

    func testDeadlineWithinTheAllowedClockSkewStillOutranksAnEarlierOne() throws {
        typealias Change = PrivateCloudSignalStore.Change
        let record = CKRecord(recordType: "JikaSignal")
        let latest = CloudSignal(id: UUID(), offer: sealed(1), expiresAt: now.addingTimeInterval(330))
        let earlier = CloudSignal(id: UUID(), offer: sealed(2), expiresAt: now.addingTimeInterval(300))

        XCTAssertTrue(try Change.offer(latest).apply(to: record, now: now))
        XCTAssertThrowsError(try Change.offer(earlier).apply(to: record, now: now))
        XCTAssertEqual(try PrivateCloudSignalStore.signal(from: record, now: now), latest)
        XCTAssertTrue(try Change.clear(latest.id).apply(to: record, now: now))
        XCTAssertThrowsError(try Change.offer(earlier).apply(to: record, now: now))
    }

    func testRejectsMalformedTokensAndExpiredAnswers() throws {
        typealias Change = PrivateCloudSignalStore.Change
        let record = CKRecord(recordType: "JikaSignal")
        let deadline = now.addingTimeInterval(300)
        let valid = CloudSignal(id: UUID(), offer: sealed(1), expiresAt: deadline)
        for token in ["SDP in plaintext", "PLS1.!", "PLS1." + String(repeating: "A", count: 192 * 1024)] {
            XCTAssertThrowsError(try Change.offer(.init(id: UUID(), offer: token, expiresAt: deadline))
                .apply(to: record, now: now))
            XCTAssertNil(record["offer"])
        }
        XCTAssertTrue(try Change.offer(valid).apply(to: record, now: now))
        XCTAssertNil(try PrivateCloudSignalStore.signal(from: record, now: deadline))
        XCTAssertThrowsError(try Change.answer(valid.id, sealed(2)).apply(to: record, now: deadline))
        record["answer"] = Data(repeating: 0, count: 2)
        XCTAssertThrowsError(try PrivateCloudSignalStore.signal(from: record, now: now))
    }
}
