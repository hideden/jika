import CloudKit
import CryptoKit
import Foundation

struct CloudSignal: Equatable {
    let id: UUID
    let offer: String
    let expiresAt: Date
    var answer: String?
}

@MainActor
protocol CloudSignalStore: AnyObject {
    func checkAccount() async throws
    func confirmsSameAppleAccount() async throws -> Bool
    func fetch(pair: String) async throws -> CloudSignal?
    func putOffer(_ offer: CloudSignal, pair: String) async throws
    func putAnswer(_ token: String, for attempt: UUID, pair: String) async throws
    func clear(attempt: UUID, pair: String) async throws
}

extension CloudSignalStore {
    func confirmsSameAppleAccount() async throws -> Bool { false }
}

enum CloudSignalStoreError: LocalizedError {
    case account, restricted, invalidRecord, expired, replaced, configuration, storage
    case invalidInvitation, accountChanged, sharedAccountChanged, sharedUnavailable
    case network(retryAfter: TimeInterval), busy(retryAfter: TimeInterval)
    case service(String)

    static func retryDelay(for error: Error) -> TimeInterval? {
        guard let failure = error as? Self else { return nil }
        switch failure {
        case let .network(delay), let .busy(delay): return delay
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .account: return L("cloud.account.sign.in.required")
        case .restricted: return L("cloud.access.restricted")
        case .invalidRecord: return L("cloud.connection.code.unreadable")
        case .expired: return L("cloud.connection.code.expired")
        case .replaced: return L("cloud.connection.ended")
        case .network: return L("cloud.connection.failed")
        case .busy: return L("cloud.busy")
        case .configuration: return L("cloud.container.unavailable")
        case .storage: return L("cloud.storage.insufficient")
        case .invalidInvitation: return L("cloud.invitation.link.invalid")
        case .accountChanged: return L("cloud.account.changed")
        case .sharedAccountChanged: return L("cloud.share.account.hint")
        case .sharedUnavailable: return L("cloud.share.unavailable")
        case let .service(description): return L(.cloudExchangeError(description))
        }
    }
}

// One record per ordered device pair. Compare-and-save its change tag on
// every write, including cleanup, so a late Answer or cleanup cannot alter a newer Offer.
@MainActor
final class PrivateCloudSignalStore: CloudSignalStore {
    private let location: CloudSignalLocation?
    private lazy var container = CKContainer(identifier: CloudConnectionSharing.containerIdentifier)
    private var privateAccount: CKRecord.ID?

    init(location: CloudSignalLocation? = nil) {
        self.location = location
    }

    func checkAccount() async throws {
        try await CloudConnectionSharing.withRetry {
            if let location {
                _ = try await location.validatedDatabase(in: container)
            } else {
                try await CloudConnectionSharing.checkAccount(in: container)
                try await verifyPrivateAccount()
            }
        }
    }

    func confirmsSameAppleAccount() async throws -> Bool {
        // A signal read from the default private zone is scoped to the
        // local iCloud account. A shared zone does not prove account equality.
        guard location == nil, privateAccount != nil else { return false }
        try await verifyPrivateAccount()
        return true
    }

    func fetch(pair: String) async throws -> CloudSignal? {
        let id = try recordID(pair: pair)
        return try await CloudConnectionSharing.withRetry {
            let database = try await signalDatabase()
            guard let record = try await load(id, in: database) else { return nil }
            if location == nil { try await verifyPrivateAccount() }
            let now = Date()
            if let deadline = record["expiresAt"] as? Date, deadline <= now,
               let name = record["attempt"] as? String, let attempt = UUID(uuidString: name),
               try Change.clear(attempt).apply(to: record, now: now) {
                try await save(record, in: database)
                return nil
            }
            return try Self.signal(from: record, now: now)
        }
    }

    func putOffer(_ offer: CloudSignal, pair: String) async throws {
        try await write(.offer(offer), pair: pair)
    }

    func putAnswer(_ token: String, for attempt: UUID, pair: String) async throws {
        try await write(.answer(attempt, token), pair: pair)
    }

    func clear(attempt: UUID, pair: String) async throws {
        try await write(.clear(attempt), pair: pair)
    }

    private func recordID(pair: String) throws -> CKRecord.ID {
        guard !pair.isEmpty, pair.utf8.count <= 256 else { throw CloudSignalStoreError.invalidRecord }
        let digest = SHA256.hash(data: Data(pair.utf8)).map { String(format: "%02x", $0) }.joined()
        return CKRecord.ID(recordName: "jika-v1-" + digest, zoneID: location?.zoneID ?? CKRecordZone.default().zoneID)
    }

    private func signalDatabase() async throws -> CKDatabase {
        if let location { return try await location.validatedDatabase(in: container) }
        try await verifyPrivateAccount()
        return container.privateCloudDatabase
    }

    private func verifyPrivateAccount() async throws {
        let account = try await container.userRecordID()
        if let privateAccount, privateAccount != account { throw CloudSignalStoreError.accountChanged }
        privateAccount = account
    }

    private func load(_ id: CKRecord.ID, in database: CKDatabase) async throws -> CKRecord? {
        do {
            return try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private func write(_ change: Change, pair: String) async throws {
        let id = try recordID(pair: pair)
        try await CloudConnectionSharing.withRetry {
            let database = try await signalDatabase()
            let record = try await load(id, in: database) ?? CKRecord(recordType: "JikaSignal", recordID: id)
            if location == nil { try await verifyPrivateAccount() }
            try Task.checkCancellation()
            guard try change.apply(to: record, now: Date()) else { return }
            try await save(record, in: database)
        }
    }

    private func save(_ record: CKRecord, in database: CKDatabase) async throws {
        try Task.checkCancellation()
        let result = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
        )
        guard let saved = result.saveResults[record.recordID] else { throw CloudSignalStoreError.invalidRecord }
        _ = try saved.get()
    }

    private static func bytes(_ token: String) throws -> Data {
        guard token.hasPrefix("PLS1."), token.utf8.count <= 192 * 1024,
              let data = Data(base64Encoded: String(token.dropFirst(5))), data.count > 112 else {
            throw CloudSignalStoreError.invalidRecord
        }
        return data
    }

    private static func token(_ value: Any?) throws -> String {
        guard let bytes = value as? Data, bytes.count > 112, bytes.count <= ((192 * 1024 - 5) / 4) * 3 else {
            throw CloudSignalStoreError.invalidRecord
        }
        return "PLS1." + bytes.base64EncodedString()
    }

    static func signal(from record: CKRecord, now: Date) throws -> CloudSignal? {
        guard record.recordType == "JikaSignal" else { throw CloudSignalStoreError.invalidRecord }
        guard record["offer"] != nil else { return nil }
        guard let rawID = record["attempt"] as? String, let id = UUID(uuidString: rawID),
              let deadline = record["expiresAt"] as? Date else { throw CloudSignalStoreError.invalidRecord }
        guard deadline > now else { return nil }
        guard deadline.timeIntervalSince(now) <= 330 else { throw CloudSignalStoreError.invalidRecord }
        return try CloudSignal(id: id, offer: token(record["offer"]), expiresAt: deadline,
                               answer: record["answer"].map { try token($0) })
    }

    enum Change {
        case offer(CloudSignal), answer(UUID, String), clear(UUID)

        @MainActor
        func apply(to record: CKRecord, now: Date) throws -> Bool {
            guard record.recordType == "JikaSignal" else { throw CloudSignalStoreError.invalidRecord }
            let currentID = (record["attempt"] as? String).flatMap(UUID.init(uuidString:))
            let currentDeadline = record["expiresAt"] as? Date
            switch self {
            case let .offer(signal):
                guard signal.expiresAt > now else { throw CloudSignalStoreError.expired }
                guard signal.answer == nil, signal.expiresAt.timeIntervalSince(now) <= 330 else {
                    throw CloudSignalStoreError.invalidRecord
                }
                let bytes = try PrivateCloudSignalStore.bytes(signal.offer)
                if currentID == signal.id {
                    guard record["offer"] as? Data == bytes else { throw CloudSignalStoreError.replaced }
                    return false
                }
                if let currentDeadline, currentDeadline >= signal.expiresAt { throw CloudSignalStoreError.replaced }
                record["attempt"] = signal.id.uuidString
                record["expiresAt"] = signal.expiresAt
                record["offer"] = bytes
                record["answer"] = nil
            case let .answer(id, token):
                guard currentID == id, record["offer"] != nil else { throw CloudSignalStoreError.replaced }
                guard let currentDeadline, currentDeadline > now else { throw CloudSignalStoreError.expired }
                let bytes = try PrivateCloudSignalStore.bytes(token)
                if let existing = record["answer"] {
                    guard existing as? Data == bytes else { throw CloudSignalStoreError.replaced }
                    return false
                }
                record["answer"] = bytes
            case let .clear(id):
                guard currentID == id, record["offer"] != nil || record["answer"] != nil else { return false }
                // Keep the attempt and deadline as a tombstone for in-flight retries.
                record["offer"] = nil
                record["answer"] = nil
            }
            return true
        }
    }

}
