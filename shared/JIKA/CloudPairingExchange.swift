import CloudKit
import CryptoKit
import Foundation

@MainActor
enum CloudPairingExchange {
    struct PendingKey: Codable, Equatable {
        let code: String
        let expiresAt: Date
        fileprivate let location: CloudSignalLocation
        fileprivate let publication: String
        fileprivate let ownPublication: String?
        fileprivate var protocolVersion: Int?

        var registrationRevision: UUID? {
            ownPublication.map { CloudPairingExchange.revision(own: $0, peer: publication, isOwner: location.isOwner) }
        }
    }

    private enum Failure: LocalizedError {
        case invalidKey, registrationInProgress, unavailable

        var errorDescription: String? {
            switch self {
            case .invalidKey:
                return L("iCloud の公開鍵を読み取れません。端末登録をやり直してください。")
            case .registrationInProgress:
                return L("この共有で別の端末が登録中です。登録が終了するか、期限が切れてから再試行してください。")
            case .unavailable:
                return L("iCloud で端末登録ができませんでした。時間をおいて、もう一度試してください。")
            }
        }
    }

    private static let recordType = "JikaPairingKey"
    private static let keyLifetime: TimeInterval = 10 * 60
    private static let clockSkew: TimeInterval = 60

    // Reuse the deployed record type and fields. Older apps continue to see a
    // bare public key in their usual record and ignore the companion record.
    struct ProtocolAdvertisement: Codable, Equatable {
        let supportedProtocolVersions: [Int]
        let replyingTo: String?
        let protocolVersion: Int?
    }

    nonisolated static func revision(own: String, peer: String, isOwner: Bool) -> UUID {
        let publications = isOwner ? [own, peer] : [peer, own]
        let digest = SHA256.hash(data: Data((["JIKA.shared.pairing.v1"] + publications).joined(separator: "\n").utf8))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    static func exchange(ownCode: String, location: CloudSignalLocation, retired: [String: UUID]) async throws -> PendingKey? {
        try validate(ownCode)

        let ownID = recordID(isOwner: location.isOwner, in: location.zoneID)
        let peerID = recordID(isOwner: !location.isOwner, in: location.zoneID)
        return try await withDatabase(for: location) { database in
            let ownMetaID = metadataID(for: ownID)
            let peerMetaID = metadataID(for: peerID)
            let records = try await loadTogether([ownID, ownMetaID, peerID, peerMetaID], from: database)
            let peer = records[peerID]
            let own = records[ownID] ?? CKRecord(recordType: recordType, recordID: ownID)
            if let peer, let ownGeneration = publication(of: own), let peerGeneration = publication(of: peer),
               let peerFingerprint = publisher(of: peer),
               retired[peerFingerprint] == revision(own: ownGeneration, peer: peerGeneration, isOwner: location.isOwner) {
                guard publisher(of: own) == (try PairingIdentity.fingerprint(forPairingCode: ownCode)) else {
                    throw Failure.registrationInProgress
                }
                // Neither endpoint can renew a withdrawn registration from its old scratch records.
                own["publication"] = nil
            }
            let changed = try preparePublication(own, code: ownCode, peer: peer, now: Date())
            guard let ownPublication = publication(of: own) else { throw Failure.invalidKey }
            let pending = try await pendingKey(in: peer, database: database, location: location, ownPublication: ownPublication)
            let metadata = records[ownMetaID] ?? CKRecord(recordType: recordType, recordID: ownMetaID)
            let peerAdvertisement = try advertisement(in: records[peerMetaID], publication: pending?.publication)
            let selection = Result { try JIKAProtocolVersion.negotiate(peerAdvertisement?.supportedProtocolVersions) }
            let ownAdvertisement = ProtocolAdvertisement(supportedProtocolVersions: JIKAProtocolVersion.supported,
                replyingTo: pending?.publication, protocolVersion: pending == nil ? nil : try? selection.get())
            let oldAdvertisement = try advertisement(in: metadata, publication: ownPublication)
            if changed || oldAdvertisement != ownAdvertisement {
                metadata["publication"] = ownPublication
                metadata["expiresAt"] = own["expiresAt"]
                metadata["code"] = String(decoding: try JSONEncoder().encode(ownAdvertisement), as: UTF8.self)
                try await save([own, metadata], in: database)
            }
            guard var pending else { return nil }
            pending.protocolVersion = try selection.get()
            try checkSelection(peerAdvertisement, for: ownPublication, expected: pending.protocolVersion)
            return pending
        }
    }

    private static func publisher(of record: CKRecord) -> String? {
        if let code = record["code"] as? String { return try? PairingIdentity.fingerprint(forPairingCode: code) }
        let receipt = (record["publication"] as? String)?.components(separatedBy: "|") ?? []
        return receipt.count == 3 ? receipt[2] : nil
    }

    static func validateCurrent(_ pending: PendingKey, ownCode: String) async throws {
        guard let ownPublication = pending.ownPublication else { throw Failure.invalidKey }
        let location = pending.location
        try await withDatabase(for: location) { db in
            let ownID = recordID(isOwner: location.isOwner, in: location.zoneID)
            let peerID = recordID(isOwner: !location.isOwner, in: location.zoneID)
            let metaID = metadataID(for: peerID)
            let records = try await loadTogether([ownID, peerID, metaID], from: db)
            guard let own = records[ownID], let peer = records[peerID], try matches(own, publication: ownPublication, code: ownCode),
                  try matches(peer, publication: pending.publication, code: pending.code) else { throw Failure.invalidKey }
            let advertisement = try advertisement(in: records[metaID], publication: pending.publication)
            guard try JIKAProtocolVersion.negotiate(advertisement?.supportedProtocolVersions) == (pending.protocolVersion ?? 1)
            else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
            try checkSelection(advertisement, for: ownPublication, expected: pending.protocolVersion)
        }
    }

    private static func matches(_ record: CKRecord, publication expected: String, code: String) throws -> Bool {
        guard publication(of: record) == expected, (record["expiresAt"] as? Date ?? .distantPast) > .now else { return false }
        if record["code"] == nil, record["publication"] as? String == expected { return true }
        return try publisher(of: record) == PairingIdentity.fingerprint(forPairingCode: code)
    }

    static func consume(_ pending: PendingKey) async throws {
        let location = pending.location
        let peerID = recordID(isOwner: !location.isOwner, in: location.zoneID)

        try await withDatabase(for: location) { database in
            guard let record = try await load(peerID, from: database),
                  try markConsumed(record, code: pending.code, publication: pending.publication,
                                   by: pending.ownPublication) else { return }
            try await save([record], in: database)
        }
    }

    private static func withDatabase<T>(for location: CloudSignalLocation,
                                        _ operation: (CKDatabase) async throws -> T) async throws -> T {
        let container = CKContainer(identifier: CloudConnectionSharing.containerIdentifier)
        do {
            return try await CloudConnectionSharing.withRetry {
                let database = try await location.validatedDatabase(in: container)
                return try await operation(database)
            }
        } catch CloudSignalStoreError.service {
            throw Failure.unavailable
        }
    }

    private static func recordID(isOwner: Bool, in zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: isOwner ? "jika-pairing-owner" : "jika-pairing-participant", zoneID: zoneID)
    }

    private static func validate(_ code: String) throws {
        guard code.utf8.count < 128,
              (try? PairingIdentity.fingerprint(forPairingCode: code)) != nil else { throw Failure.invalidKey }
    }

    static func preparePublication(_ record: CKRecord, code: String, peer: CKRecord?, now: Date) throws -> Bool {
        if let expiresAt = record["expiresAt"] as? Date,
           expiresAt > now, expiresAt.timeIntervalSince(now) <= keyLifetime + clockSkew,
           publication(of: record) != nil {
            if let existing = record["code"] as? String {
                guard existing == code else { throw Failure.registrationInProgress }
                return false
            }
            // One peer may already have approved. Its other half can still fetch the remaining key.
            let receipt = (record["publication"] as? String)?.components(separatedBy: "|") ?? []
            if receipt.count == 3, let peer, peer["code"] != nil,
               (peer["expiresAt"] as? Date ?? .distantPast) > now, publication(of: peer) == receipt[1] {
                guard try PairingIdentity.fingerprint(forPairingCode: code) == receipt[2] else {
                    throw Failure.registrationInProgress
                }
                return false
            }
        }

        record["code"] = code
        record["publication"] = UUID().uuidString
        record["expiresAt"] = now.addingTimeInterval(keyLifetime)
        return true
    }

    static func markConsumed(_ record: CKRecord, code: String, publication: String, by ownPublication: String?) throws -> Bool {
        guard record["code"] as? String == code, record["publication"] as? String == publication else { return false }
        if let ownPublication {
            let fingerprint = try PairingIdentity.fingerprint(forPairingCode: code)
            record["publication"] = "\(publication)|\(ownPublication)|\(fingerprint)"
        }
        record["code"] = nil
        return true
    }

    private static func pendingKey(in record: CKRecord?, database: CKDatabase, location: CloudSignalLocation,
                                   ownPublication: String) async throws -> PendingKey? {
        guard let record, let value = record["code"] else { return nil }
        guard let expiresAt = record["expiresAt"] as? Date,
              let publication = publication(of: record), record["publication"] as? String == publication,
              let code = value as? String else { throw Failure.invalidKey }

        let remaining = expiresAt.timeIntervalSinceNow
        if remaining <= 0 {
            record["code"] = nil
            try await save([record], in: database)
            return nil
        }
        guard remaining <= keyLifetime + clockSkew else { throw Failure.invalidKey }
        try validate(code)
        return PendingKey(code: code, expiresAt: expiresAt, location: location, publication: publication,
                          ownPublication: ownPublication)
    }

    private static func publication(of record: CKRecord) -> String? {
        guard let value = record["publication"] as? String, value.utf8.count <= 106,
              let first = value.components(separatedBy: "|").first, first.utf8.count == 36,
              UUID(uuidString: first) != nil else { return nil }
        return first
    }

    private static func load(_ id: CKRecord.ID, from database: CKDatabase) async throws -> CKRecord? {
        do {
            let record = try await database.record(for: id)
            guard record.recordType == recordType else { throw Failure.invalidKey }
            return record
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private static func metadataID(for key: CKRecord.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: key.recordName + "-protocol", zoneID: key.zoneID)
    }

    static func advertisement(in record: CKRecord?, publication: String?) throws -> ProtocolAdvertisement? {
        guard let publication, let record, record["publication"] as? String == publication else { return nil }
        guard let text = record["code"] as? String, text.utf8.count <= 4096,
              let value = try? JSONDecoder().decode(ProtocolAdvertisement.self, from: Data(text.utf8))
        else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        return value
    }

    private static func checkSelection(_ peer: ProtocolAdvertisement?, for publication: String, expected: Int?) throws {
        guard let peer, peer.replyingTo == publication, let selection = peer.protocolVersion else { return }
        guard try JIKAProtocolVersion.validateSelection(selection, offered: JIKAProtocolVersion.supported) == (expected ?? 1)
        else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
    }

    private static func loadTogether(_ ids: [CKRecord.ID], from database: CKDatabase) async throws -> [CKRecord.ID: CKRecord] {
        let result = try await database.records(for: ids)
        var records: [CKRecord.ID: CKRecord] = [:]
        for id in ids {
            guard let item = result[id] else { throw Failure.invalidKey }
            do {
                let record = try item.get()
                guard record.recordType == recordType else { throw Failure.invalidKey }
                records[id] = record
            } catch let error as CKError where error.code == .unknownItem { continue }
        }
        return records
    }

    private static func save(_ records: [CKRecord], in database: CKDatabase) async throws {
        try Task.checkCancellation()
        let result = try await database.modifyRecords(
            saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
        )
        for record in records {
            guard let saved = result.saveResults[record.recordID] else { throw Failure.invalidKey }
            _ = try saved.get()
        }
    }
}
