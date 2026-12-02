import CloudKit
import XCTest
@testable import JIKA

@MainActor
final class LegacyCloudShareRetirementTests: XCTestCase {
    private final class Store: LegacyCloudShareStore {
        var account = CKRecord.ID(recordName: "initial-account")
        var zones: [CKRecordZone.ID] = []
        var shares: [CKRecord.ID: CKShare] = [:]
        var fetched: [CKRecord.ID] = []
        var deleted: [CKRecord.ID] = []
        var failingDelete: CKRecord.ID?
        var keptAfterDelete: CKRecord.ID?
        var afterFetch: (() -> Void)?

        func accountID() async throws -> CKRecord.ID { account }
        func zoneIDs() async throws -> [CKRecordZone.ID] { zones }

        func share(for id: CKRecord.ID) async throws -> CKShare? {
            fetched.append(id)
            afterFetch?()
            return shares[id]
        }

        func deleteShare(_ id: CKRecord.ID) async throws {
            deleted.append(id)
            if id == failingDelete { throw CKError(.permissionFailure) }
            if id != keptAfterDelete { shares.removeValue(forKey: id) }
        }

        @discardableResult
        func addZone(_ name: String, owner: String = CKCurrentUserDefaultName, type: String? = nil) -> CKRecord.ID {
            let zone = CKRecordZone.ID(zoneName: name, ownerName: owner)
            let share = CKShare(recordZoneID: zone)
            if let type { share[CKShare.SystemFieldKey.shareType] = type }
            zones.append(zone)
            shares[share.recordID] = share
            return share.recordID
        }
    }

    private func name(_ digit: Character) -> String {
        "jika-connection-" + String(repeating: digit, count: 32)
    }

    func testRevokesOnlyOldZoneWideInvitationsOwnedByThisAccount() async throws {
        let store = Store()
        let mac = store.addZone(name("a"), type: "dev.hideden.jika.mac")
        let phone = store.addZone(name("b"), owner: store.account.recordName, type: "dev.hideden.jika.phone")
        let untyped = store.addZone(name("c"))
        let otherType = store.addZone(name("d"), type: "another.share")
        let external = store.addZone(name("e"), owner: "another-owner", type: "dev.hideden.jika.mac")
        let uppercase = store.addZone(name("F"), type: "dev.hideden.jika.mac")
        let truncated = store.addZone(String(name("a").dropLast()), type: "dev.hideden.jika.mac")
        store.zones.append(CKRecordZone.default().zoneID)

        let result = try await LegacyCloudShareRetirement.run(in: store)

        XCTAssertEqual(result.revoked, 3)
        XCTAssertEqual(result.failures, 0)
        XCTAssertEqual(Set(store.deleted), [mac, phone, untyped])
        XCTAssertEqual(Set(store.shares.keys), [otherType, external, uppercase, truncated])
        XCTAssertEqual(Set(store.fetched), [mac, phone, untyped, otherType])
        XCTAssertTrue(store.deleted.allSatisfy { $0.recordName == CKRecordNameZoneWideShare })

        let repeated = try await LegacyCloudShareRetirement.run(in: store)
        XCTAssertEqual(repeated.revoked, 0)
        XCTAssertEqual(repeated.failures, 0)
        XCTAssertEqual(store.deleted.count, 3)
    }

    func testRetriesUnconfirmedAndFailedRevocationsWithoutRepeatingConfirmedDeletions() async throws {
        let store = Store()
        let confirmed = store.addZone(name("1"), type: "dev.hideden.jika.phone")
        let failed = store.addZone(name("2"), type: "dev.hideden.jika.mac")
        let stillPresent = store.addZone(name("3"), type: "dev.hideden.jika.mac")
        store.failingDelete = failed
        store.keptAfterDelete = stillPresent

        let first = try await LegacyCloudShareRetirement.run(in: store)
        XCTAssertEqual(first.revoked, 1)
        XCTAssertEqual(first.failures, 2)
        XCTAssertNil(store.shares[confirmed])

        store.failingDelete = nil
        store.keptAfterDelete = nil
        store.deleted.removeAll()
        let retried = try await LegacyCloudShareRetirement.run(in: store)
        XCTAssertEqual(retried.revoked, 2)
        XCTAssertEqual(retried.failures, 0)
        XCTAssertEqual(Set(store.deleted), [failed, stillPresent])
        XCTAssertTrue(store.shares.isEmpty)
    }

    func testAccountSwitchAfterFetchingTheSharePreventsDeletion() async throws {
        let store = Store()
        let id = store.addZone(name("4"), type: "dev.hideden.jika.mac")
        store.afterFetch = { [weak store] in store?.account = CKRecord.ID(recordName: "next-account") }

        do {
            _ = try await LegacyCloudShareRetirement.run(in: store)
            XCTFail("An account change must stop the entire scan")
        } catch CloudSignalStoreError.accountChanged {}
        XCTAssertTrue(store.deleted.isEmpty)
        XCTAssertNotNil(store.shares[id])
    }
}
