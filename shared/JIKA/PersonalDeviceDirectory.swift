import CloudKit
import Foundation

enum PersonalDeviceKind: String, Codable, Sendable {
    case mac, phone
}

struct PersonalDevice: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let kind: PersonalDeviceKind
    var revokedPairings: [String: UUID]? = nil
    var supportedProtocolVersions: [Int]?
}

struct PersonalDeviceExchange: Equatable, Identifiable, Sendable {
    let id: UUID
    let source: String
    let target: String
    let sourceCode: String
    let targetCode: String?
    let expiresAt: Date
    let sourceApproved: Bool
    let targetApproved: Bool
    var supportedProtocolVersions: [Int]?
    var protocolVersion: Int?
}

@MainActor
protocol PersonalDeviceDirectoryStore: AnyObject {
    func retireLegacyShares() async throws -> Bool
    func register(_ device: PersonalDevice) async throws -> [PersonalDevice]
    func devices() async throws -> [PersonalDevice]
    func beginExchange(id: UUID, source: String, target: String, sourceCode: String) async throws -> PersonalDeviceExchange
    func pendingExchange(target: String) async throws -> PersonalDeviceExchange?
    func respond(to exchange: PersonalDeviceExchange, targetCode: String) async throws -> PersonalDeviceExchange
    func acknowledge(_ exchange: PersonalDeviceExchange, by fingerprint: String) async throws -> PersonalDeviceExchange
    func cancel(_ exchange: PersonalDeviceExchange, by fingerprint: String) async throws
}

@MainActor
protocol PersonalDeviceDirectoryManaging: AnyObject {
    func devices() async throws -> [PersonalDevice]
    func removeDevice(fingerprint: String) async throws -> [PersonalDevice]
}

enum PersonalDeviceDirectoryError: LocalizedError {
    case invalidDevice, invalidExchange, busy, expired, replaced

    var errorDescription: String? {
        switch self {
        case .invalidDevice: return L("cloud.devices.read.failed")
        case .invalidExchange: return L("cloud.pairing.details.invalid")
        case .busy: return L("pairing.remote.busy")
        case .expired: return L("pairing.timeout")
        case .replaced: return L("pairing.session.ended")
        }
    }
}

@MainActor
final class CloudPersonalDeviceDirectory: PersonalDeviceDirectoryStore, PersonalDeviceDirectoryManaging {
    private static let directoryType = "JikaDeviceDirectory"
    private static let inboxType = "JikaDeviceRegistration"
    private static let directoryID = CKRecord.ID(recordName: "jika-device-directory-v1")
    private static let lifetime: TimeInterval = 5 * 60
    private static let clockSkew: TimeInterval = 60
    private static let rosterLimit = 512 * 1024
    private static let inboxLimit = 4 * 1024

    private lazy var container = CKContainer(identifier: PrivateCloudKit.containerIdentifier)
    private var account: CKRecord.ID?

    func retireLegacyShares() async throws -> Bool {
        let report = try await LegacyCloudShareRetirement.run()
        GuestDiagnostics.record("icloud.share.retirement revoked=\(report.revoked) failures=\(report.failures)")
        return report.failures == 0
    }

    // Closing a slot clears both codes in the same save as the final ack. The
    // remaining receipt makes retries after a lost save response idempotent.
    private struct Inbox: Codable, Equatable {
        let id: UUID
        let source: String
        let target: String
        let expiresAt: Date
        var sourceCode: String?
        var targetCode: String?
        var sourceApproved = false
        var targetApproved = false
        var supportedProtocolVersions: [Int]?
        var protocolVersion: Int?

        func matches(_ exchange: PersonalDeviceExchange) -> Bool {
            id == exchange.id && source == exchange.source && target == exchange.target && expiresAt == exchange.expiresAt
        }

        var pending: PersonalDeviceExchange? {
            sourceCode.map { result(sourceCode: $0, targetCode: targetCode) }
        }

        func result(sourceCode: String, targetCode: String?) -> PersonalDeviceExchange {
            PersonalDeviceExchange(id: id, source: source, target: target, sourceCode: sourceCode,
                                   targetCode: targetCode, expiresAt: expiresAt,
                                   sourceApproved: sourceApproved, targetApproved: targetApproved,
                                   supportedProtocolVersions: supportedProtocolVersions, protocolVersion: protocolVersion)
        }

        mutating func clearCodes() {
            sourceCode = nil
            targetCode = nil
        }
    }

    func register(_ device: PersonalDevice) async throws -> [PersonalDevice] {
        guard Self.isFingerprint(device.id) else { throw PersonalDeviceDirectoryError.invalidDevice }
        return try await withDatabase { database in
            let record = try await load(Self.directoryID, ofType: Self.directoryType, in: database)
                ?? CKRecord(recordType: Self.directoryType, recordID: Self.directoryID)
            var roster = try readDevices(record)
            // Only advertise withdrawals to devices in this Apple Account's private directory.
            let known = Set(roster.map(\.id))
            let revoked = (device.revokedPairings ?? [:]).filter { known.contains($0.key) && $0.key != device.id }
            let entry = PersonalDevice(id: device.id, name: Self.deviceName(device.name, kind: device.kind),
                                       kind: device.kind, revokedPairings: revoked.isEmpty ? nil : revoked,
                                       supportedProtocolVersions: device.supportedProtocolVersions)
            if let index = roster.firstIndex(where: { $0.id == entry.id }) {
                guard roster[index].kind == entry.kind else { throw PersonalDeviceDirectoryError.invalidDevice }
                guard roster[index] != entry else { return roster }
                roster[index] = entry
            } else {
                roster.append(entry)
            }
            roster.sort { $0.id < $1.id }
            try await save(roster, to: record, limit: Self.rosterLimit, in: database)
            return roster
        }
    }

    func devices() async throws -> [PersonalDevice] {
        try await withDatabase { database in
            try await readDevices(load(Self.directoryID, ofType: Self.directoryType, in: database))
        }
    }

    func removeDevice(fingerprint: String) async throws -> [PersonalDevice] {
        guard Self.isFingerprint(fingerprint) else { throw PersonalDeviceDirectoryError.invalidDevice }
        return try await withDatabase { database in
            guard let record = try await load(Self.directoryID, ofType: Self.directoryType, in: database) else {
                return []
            }
            let result = try removeDevice(fingerprint: fingerprint, from: record)
            if result.changed { try await save(record, in: database) }
            return result.devices
        }
    }

    func removeDevice(fingerprint: String, from record: CKRecord) throws -> (devices: [PersonalDevice], changed: Bool) {
        var devices = try readDevices(record)
        guard let index = devices.firstIndex(where: { $0.id == fingerprint }) else { return (devices, false) }
        // Retain fields from newer clients on every other entry in the shared roster.
        guard let data = record["payload"] as? Data,
              var entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PersonalDeviceDirectoryError.invalidDevice
        }
        entries.remove(at: index)
        let payload = try JSONSerialization.data(withJSONObject: entries, options: [.withoutEscapingSlashes])
        guard payload.count <= Self.rosterLimit else { throw CloudSignalStoreError.storage }
        record["payload"] = payload
        devices.remove(at: index)
        return (devices, true)
    }

    func beginExchange(id: UUID, source: String, target: String, sourceCode: String) async throws -> PersonalDeviceExchange {
        let candidate = Inbox(id: id, source: source, target: target,
                              expiresAt: Date().addingTimeInterval(Self.lifetime), sourceCode: sourceCode,
                              supportedProtocolVersions: JIKAProtocolVersion.supported)
        try validate(candidate, target: target)
        return try await withDatabase { database in
            let roster = try await readDevices(load(Self.directoryID, ofType: Self.directoryType, in: database))
            guard roster.contains(where: { $0.id == source }),
                  let targetDevice = roster.first(where: { $0.id == target && $0.kind == .mac }) else {
                throw PersonalDeviceDirectoryError.invalidDevice
            }
            _ = try JIKAProtocolVersion.negotiate(targetDevice.supportedProtocolVersions)
            let recordID = Self.inboxID(target: target)
            let record = try await load(recordID, ofType: Self.inboxType, in: database)
                ?? CKRecord(recordType: Self.inboxType, recordID: recordID)
            if let current = try readInbox(record, target: target), current.expiresAt > Date(), let pending = current.pending {
                guard pending.source == source, pending.sourceCode == sourceCode else {
                    throw PersonalDeviceDirectoryError.busy
                }
                // Resume only this request's own slot, as after a lost save response. The comparison
                // code covers the id, so a slot stored under any other id is replaced, never adopted.
                if current.id == candidate.id { return pending }
            }
            guard candidate.expiresAt > Date(), let pending = candidate.pending else {
                throw PersonalDeviceDirectoryError.expired
            }
            try await save(candidate, to: record, limit: Self.inboxLimit, in: database, before: candidate.expiresAt)
            return pending
        }
    }

    func pendingExchange(target: String) async throws -> PersonalDeviceExchange? {
        guard Self.isFingerprint(target) else { throw PersonalDeviceDirectoryError.invalidDevice }
        return try await withDatabase { database in
            guard let record = try await load(Self.inboxID(target: target), ofType: Self.inboxType, in: database),
                  let current = try readInbox(record, target: target) else { return nil }
            if current.expiresAt <= Date() {
                try await discardPayload(of: record, in: database)
                return nil
            }
            return current.pending
        }
    }

    func respond(to exchange: PersonalDeviceExchange, targetCode: String) async throws -> PersonalDeviceExchange {
        try validateCode(targetCode, fingerprint: exchange.target)
        return try await update(exchange) { current in
            guard current.sourceCode == exchange.sourceCode,
                  current.targetCode == nil || current.targetCode == targetCode else {
                throw PersonalDeviceDirectoryError.replaced
            }
            current.targetCode = targetCode
            current.protocolVersion = try JIKAProtocolVersion.negotiate(current.supportedProtocolVersions)
            return current.result(sourceCode: exchange.sourceCode, targetCode: targetCode)
        }
    }

    func acknowledge(_ exchange: PersonalDeviceExchange, by fingerprint: String) async throws -> PersonalDeviceExchange {
        guard fingerprint == exchange.source || fingerprint == exchange.target,
              let targetCode = exchange.targetCode else { throw PersonalDeviceDirectoryError.invalidExchange }
        try validateCode(targetCode, fingerprint: exchange.target)
        return try await update(exchange) { current in
            _ = try JIKAProtocolVersion.validateSelection(current.protocolVersion, offered: current.supportedProtocolVersions)
            if current.sourceCode == nil && current.sourceApproved && current.targetApproved {
                return current.result(sourceCode: exchange.sourceCode, targetCode: targetCode)
            }
            guard current.sourceCode == exchange.sourceCode, current.targetCode == targetCode else {
                throw PersonalDeviceDirectoryError.replaced
            }
            if fingerprint == current.source { current.sourceApproved = true }
            else { current.targetApproved = true }
            if current.sourceApproved && current.targetApproved { current.clearCodes() }
            return current.result(sourceCode: exchange.sourceCode, targetCode: targetCode)
        }
    }

    func cancel(_ exchange: PersonalDeviceExchange, by fingerprint: String) async throws {
        guard Self.isFingerprint(exchange.target), fingerprint == exchange.source || fingerprint == exchange.target else {
            throw PersonalDeviceDirectoryError.invalidExchange
        }
        try await withDatabase { database in
            guard let record = try await load(Self.inboxID(target: exchange.target), ofType: Self.inboxType, in: database),
                  let current = try readInbox(record, target: exchange.target), current.matches(exchange),
                  current.sourceCode != nil else { return }
            try await discardPayload(of: record, in: database)
        }
    }

    private func update(_ exchange: PersonalDeviceExchange,
                        apply: (inout Inbox) throws -> PersonalDeviceExchange) async throws -> PersonalDeviceExchange {
        guard Self.isFingerprint(exchange.target) else { throw PersonalDeviceDirectoryError.invalidExchange }
        try validateCode(exchange.sourceCode, fingerprint: exchange.source)
        return try await withDatabase { database in
            guard let record = try await load(Self.inboxID(target: exchange.target), ofType: Self.inboxType, in: database),
                  let current = try readInbox(record, target: exchange.target), current.matches(exchange) else {
                throw PersonalDeviceDirectoryError.replaced
            }
            guard current.expiresAt > Date() else {
                try await discardPayload(of: record, in: database)
                throw PersonalDeviceDirectoryError.expired
            }
            var next = current
            let result = try apply(&next)
            if next != current {
                try await save(next, to: record, limit: Self.inboxLimit, in: database, before: current.expiresAt)
            }
            return result
        }
    }

    private func readDevices(_ record: CKRecord?) throws -> [PersonalDevice] {
        guard let record, let value = record["payload"] else { return [] }
        guard let data = value as? Data, data.count <= Self.rosterLimit,
              let roster = try? JSONDecoder().decode([PersonalDevice].self, from: data),
              Set(roster.map(\.id)).count == roster.count,
              roster.allSatisfy({ Self.isFingerprint($0.id) && $0.name == Self.deviceName($0.name, kind: $0.kind) }) else {
            throw PersonalDeviceDirectoryError.invalidDevice
        }
        return roster
    }

    private func readInbox(_ record: CKRecord, target: String) throws -> Inbox? {
        guard let value = record["payload"] else { return nil }
        guard let data = value as? Data, data.count <= Self.inboxLimit,
              let inbox = try? JSONDecoder().decode(Inbox.self, from: data) else {
            throw PersonalDeviceDirectoryError.invalidExchange
        }
        // A slot written by a clock that ran ahead reads as empty, so the next request replaces it.
        if Self.exceedsLifetime(inbox.expiresAt, now: Date()) { return nil }
        try validate(inbox, target: target)
        return inbox
    }

    static func exceedsLifetime(_ expiresAt: Date, now: Date) -> Bool {
        expiresAt.timeIntervalSince(now) > lifetime + clockSkew
    }

    private func validate(_ inbox: Inbox, target: String) throws {
        guard inbox.target == target, Self.isFingerprint(target), Self.isFingerprint(inbox.source),
              inbox.source != target, !Self.exceedsLifetime(inbox.expiresAt, now: Date()) else {
            throw PersonalDeviceDirectoryError.invalidExchange
        }
        if let sourceCode = inbox.sourceCode {
            guard !(inbox.sourceApproved && inbox.targetApproved) else { throw PersonalDeviceDirectoryError.invalidExchange }
            try validateCode(sourceCode, fingerprint: inbox.source)
            if let targetCode = inbox.targetCode { try validateCode(targetCode, fingerprint: target) }
            else if inbox.sourceApproved || inbox.targetApproved { throw PersonalDeviceDirectoryError.invalidExchange }
        } else if inbox.targetCode != nil || !inbox.sourceApproved || !inbox.targetApproved {
            throw PersonalDeviceDirectoryError.invalidExchange
        }
    }

    private func validateCode(_ code: String, fingerprint: String) throws {
        guard code.utf8.count < 128, code == code.trimmingCharacters(in: .whitespacesAndNewlines),
              (try? PairingIdentity.fingerprint(forPairingCode: code)) == fingerprint else {
            throw PersonalDeviceDirectoryError.invalidExchange
        }
    }

    private static func deviceName(_ input: String, kind: PersonalDeviceKind) -> String {
        DeviceDisplayName.normalized(input) ?? (kind == .mac ? "Mac" : "iPhone")
    }

    private static func isFingerprint(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    }

    private static func inboxID(target: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "jika-device-registration-v1-" + target)
    }

    private func withDatabase<T>(_ operation: (CKDatabase) async throws -> T) async throws -> T {
        try await PrivateCloudKit.withRetry {
            try await verifyAccount()
            let result = try await operation(container.privateCloudDatabase)
            try await verifyAccount()
            return result
        }
    }

    private func verifyAccount() async throws {
        let current = try await container.userRecordID()
        if let account, current != account { throw CloudSignalStoreError.accountChanged }
        account = current
        try Task.checkCancellation()
    }

    private func load(_ id: CKRecord.ID, ofType type: String, in database: CKDatabase) async throws -> CKRecord? {
        do {
            let record = try await database.record(for: id)
            guard record.recordType == type else { throw PersonalDeviceDirectoryError.invalidExchange }
            return record
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private func save<T: Encodable>(_ value: T, to record: CKRecord, limit: Int, in database: CKDatabase,
                                    before deadline: Date? = nil) async throws {
        let payload = try JSONEncoder().encode(value)
        guard payload.count <= limit else { throw CloudSignalStoreError.storage }
        record["payload"] = payload
        try await save(record, in: database, before: deadline)
    }

    private func discardPayload(of record: CKRecord, in database: CKDatabase) async throws {
        record["payload"] = nil
        try await save(record, in: database)
    }

    private func save(_ record: CKRecord, in database: CKDatabase, before deadline: Date? = nil) async throws {
        try await verifyAccount()
        if let deadline, deadline <= Date() { throw PersonalDeviceDirectoryError.expired }
        let response = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
        )
        guard let result = response.saveResults[record.recordID] else { throw PersonalDeviceDirectoryError.invalidExchange }
        _ = try result.get()
    }
}
