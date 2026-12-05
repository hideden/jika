import Foundation
import Security
import XCTest
@testable import JIKA

@MainActor
final class ProtectedTrustStoreTests: XCTestCase {
    private let service = "JIKA.test.trust." + UUID().uuidString
    private let account = "registered-devices"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true]
    }

    func testLargeAndEmptyRecordsSurviveReopening() throws {
        let store = ProtectedTrustStore(service: service)
        defer { SecItemDelete(query as CFDictionary) }
        // Folder bookmarks can make the permission record substantially larger than a password.
        let bookmarks = Data(repeating: 0x3B, count: 256 * 1024)
        _ = try store.update(account: account, initial: { Data() }) { _ in bookmarks }
        let reopened = ProtectedTrustStore(service: service)
        XCTAssertEqual(try reopened.read(account: account) { Data() }, bookmarks)
        _ = try reopened.update(account: account, initial: { Data() }) { _ in Data() }
        let empty = try store.read(account: account) { XCTFail("Expected the saved empty record"); return bookmarks }
        XCTAssertTrue(empty.isEmpty)
    }

    func testStaleWriterRetriesAgainstCommittedRevision() throws {
        let store = ProtectedTrustStore(service: service)
        defer { SecItemDelete(query as CFDictionary) }
        _ = try store.read(account: account) { Data([1]) }
        var attempts = 0
        let saved = try store.update(account: account, initial: { Data() }) { current in
            attempts += 1
            if attempts == 1 {
                _ = try store.update(account: account, initial: { Data() }) { $0 + Data([2]) }
            }
            return current + Data([3])
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(saved, Data([1, 2, 3]))
    }

    func testUnreadableProtectedRecordFailsWithoutReinitializing() throws {
        var item = query
        item[kSecValueData as String] = Data([1])
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        defer { SecItemDelete(query as CFDictionary) }
        let store = ProtectedTrustStore(service: service)
        XCTAssertThrowsError(try store.read(account: account) {
            XCTFail("A malformed protected record is not a fresh install")
            return Data()
        })
    }
}
