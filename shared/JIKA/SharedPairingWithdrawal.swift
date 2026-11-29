import CloudKit
import CryptoKit
import Foundation

struct SharedPairingSlot: Codable, Hashable {
    let owner: String
    let sender: String
    let recipient: String
    let revision: UUID

    var signedData: Data {
        Data(["JIKA.shared.withdrawal.v1", owner, sender, recipient, revision.uuidString].joined(separator: "\n").utf8)
    }

    func recordID(in zone: CKRecordZone.ID) -> CKRecord.ID {
        let digest = SHA256.hash(data: signedData).map { String(format: "%02x", $0) }.joined()
        return CKRecord.ID(recordName: "jika-withdrawal-" + digest, zoneID: zone)
    }
}

struct SharedPairingWithdrawal: Codable, Hashable {
    let slot: SharedPairingSlot
    let signature: Data
}

@MainActor
protocol SharedPairingWithdrawalStore: AnyObject {
    func publish(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation) async throws
    func notices(for slots: [SharedPairingSlot], at location: CloudSignalLocation) async throws -> [SharedPairingWithdrawal]
    func consume(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation) async throws
}

@MainActor
final class CloudSharedPairingWithdrawals: SharedPairingWithdrawalStore {
    private lazy var container = CKContainer(identifier: CloudConnectionSharing.containerIdentifier)
    private let recordType = "JikaPairingKey"

    func notices(for slots: [SharedPairingSlot], at location: CloudSignalLocation) async throws -> [SharedPairingWithdrawal] {
        guard !slots.isEmpty else { return [] }
        return try await CloudConnectionSharing.withRetry {
            let db = try await location.validatedDatabase(in: container)
            let byID = Dictionary(uniqueKeysWithValues: slots.map { ($0.recordID(in: location.zoneID), $0) })
            let results = try await db.records(for: Array(byID.keys), desiredKeys: ["publication", "code"])
            var notices: [SharedPairingWithdrawal] = []
            for (id, result) in results {
                do {
                    let record = try result.get()
                    guard let slot = byID[id], record.recordType == recordType,
                          record["publication"] as? String == slot.revision.uuidString,
                          let encoded = record["code"] as? String, encoded.utf8.count == 88,
                          let signature = Data(base64Encoded: encoded), signature.count == 64 else { continue }
                    notices.append(SharedPairingWithdrawal(slot: slot, signature: signature))
                } catch let error as CKError where error.code == .unknownItem { continue }
            }
            if !notices.isEmpty { try await location.verifyCurrentAccount(in: container) }
            return notices
        }
    }

    func publish(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation) async throws {
        try await update(notice, at: location, consuming: false)
    }

    func consume(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation) async throws {
        try await update(notice, at: location, consuming: true)
    }

    private func update(_ notice: SharedPairingWithdrawal, at location: CloudSignalLocation, consuming: Bool) async throws {
        try await CloudConnectionSharing.withRetry {
            let db = try await location.validatedDatabase(in: container)
            let id = notice.slot.recordID(in: location.zoneID)
            let record: CKRecord
            do { record = try await db.record(for: id) }
            catch let error as CKError where error.code == .unknownItem {
                if consuming { return }
                record = CKRecord(recordType: recordType, recordID: id)
            }
            guard record.recordType == recordType else { throw CloudSignalStoreError.invalidRecord }
            let encoded = notice.signature.base64EncodedString()
            let revision = notice.slot.revision.uuidString
            let receipt = "consumed." + Data(SHA256.hash(data: notice.signature)).base64EncodedString()
            if consuming {
                guard record["publication"] as? String == revision, record["code"] as? String == encoded else { return }
                // Keep a revision-scoped receipt so a retry after a lost response cannot re-publish the signature.
                record["code"] = nil
                record["publication"] = receipt
            } else {
                if record["publication"] as? String == receipt, record["code"] == nil { return }
                if record["publication"] as? String == revision, record["code"] as? String == encoded { return }
                record["publication"] = revision
                record["code"] = encoded
            }
            try Task.checkCancellation()
            let response = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
            guard let result = response.saveResults[id] else { throw CloudSignalStoreError.invalidRecord }
            _ = try result.get()
            try await location.verifyCurrentAccount(in: container)
        }
    }
}
