import CloudKit
import Foundation

@MainActor
protocol LegacyCloudShareStore {
    func accountID() async throws -> CKRecord.ID
    func zoneIDs() async throws -> [CKRecordZone.ID]
    func share(for id: CKRecord.ID) async throws -> CKShare?
    func deleteShare(_ id: CKRecord.ID) async throws
}

@MainActor
struct CloudKitLegacyShareStore: LegacyCloudShareStore {
    let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    func accountID() async throws -> CKRecord.ID {
        try await container.userRecordID()
    }

    func zoneIDs() async throws -> [CKRecordZone.ID] {
        try await database.allRecordZones().map(\.zoneID)
    }

    func share(for id: CKRecord.ID) async throws -> CKShare? {
        do {
            guard let share = try await database.record(for: id) as? CKShare else {
                throw CloudSignalStoreError.invalidRecord
            }
            return share
        } catch let error as CKError where Self.alreadyAbsent(error, id: id) {
            return nil
        }
    }

    func deleteShare(_ id: CKRecord.ID) async throws {
        do {
            _ = try await database.deleteRecord(withID: id)
        } catch let error as CKError where Self.alreadyAbsent(error, id: id) {
            // Another device on this account may have revoked it first.
        }
    }

    private static func alreadyAbsent(_ error: CKError, id: CKRecord.ID) -> Bool {
        let itemError = error.code == .partialFailure ? error.partialErrorsByItemID?[id] as? CKError : nil
        return [.unknownItem, .zoneNotFound, .userDeletedZone].contains((itemError ?? error).code)
    }
}

@MainActor
enum LegacyCloudShareRetirement {
    struct Report {
        var inspected = 0
        var matched = 0
        var revoked = 0
        var failures = 0
    }

    static func run() async throws -> Report {
        let container = CKContainer(identifier: PrivateCloudKit.containerIdentifier)
        return try await run(in: CloudKitLegacyShareStore(container: container))
    }

    static func run(in store: any LegacyCloudShareStore) async throws -> Report {
        let account = try await PrivateCloudKit.withRetry { try await store.accountID() }
        func checkAccount() async throws {
            guard try await store.accountID() == account else { throw CloudSignalStoreError.accountChanged }
            try Task.checkCancellation()
        }
        let zones = try await PrivateCloudKit.withRetry {
            try await checkAccount()
            return try await store.zoneIDs()
        }

        var report = Report()
        for zone in Set(zones) where isConnectionZone(zone, owner: account) {
            report.inspected += 1
            let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
            var matched = false
            do {
                let absent = try await PrivateCloudKit.withRetry {
                    try await checkAccount()
                    guard let share = try await store.share(for: id) else { return true }
                    guard isConnectionShare(share, at: id) else { return false }
                    matched = true
                    try await checkAccount()
                    try await store.deleteShare(id)
                    try await checkAccount()
                    return try await store.share(for: id) == nil
                }
                if matched {
                    if absent { report.revoked += 1 } else { report.failures += 1 }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch CloudSignalStoreError.accountChanged {
                throw CloudSignalStoreError.accountChanged
            } catch {
                report.failures += 1
            }
            if matched { report.matched += 1 }
        }
        try await PrivateCloudKit.withRetry { try await checkAccount() }
        return report
    }

    static func isConnectionZone(_ zone: CKRecordZone.ID, owner: CKRecord.ID) -> Bool {
        let prefix = "jika-connection-"
        guard zone.ownerName == CKCurrentUserDefaultName || zone.ownerName == owner.recordName,
              zone.zoneName.hasPrefix(prefix) else { return false }
        let fingerprint = zone.zoneName.dropFirst(prefix.count).utf8
        return fingerprint.count == 32 && fingerprint.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isConnectionShare(_ share: CKShare, at expectedID: CKRecord.ID) -> Bool {
        guard expectedID.recordName == CKRecordNameZoneWideShare, share.recordID == expectedID else { return false }
        // In a JIKA connection zone the zone-wide share can lack a device-kind tag.
        guard let value = share[CKShare.SystemFieldKey.shareType] else { return true }
        guard let tag = value as? String else { return false }
        return tag == "dev.hideden.jika.mac" || tag == "dev.hideden.jika.phone"
    }
}
