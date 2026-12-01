import CloudKit
import Foundation

struct CloudSignalLocation: Codable, Hashable, Sendable {
    let ownerFingerprint: String
    let isOwner: Bool
    // A display hint only. Validated zone membership and signed pairing keys determine access.
    var ownerKind: PersonalDeviceKind?
    private let zoneOwnerName: String
    private let accountName: String

    private enum CodingKeys: String, CodingKey {
        case ownerFingerprint, isOwner, ownerKind, zoneOwnerName, accountName
    }

    fileprivate init?(zoneID: CKRecordZone.ID, isOwner: Bool, accountName: String) {
        guard let fingerprint = CloudConnectionSharing.fingerprint(forZoneName: zoneID.zoneName),
              Self.validAccountNames(owner: zoneID.ownerName, local: accountName, isOwner: isOwner) else {
            return nil
        }
        ownerFingerprint = fingerprint
        zoneOwnerName = zoneID.ownerName
        self.isOwner = isOwner
        self.accountName = accountName
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ownerFingerprint == rhs.ownerFingerprint && lhs.isOwner == rhs.isOwner &&
            lhs.zoneOwnerName == rhs.zoneOwnerName && lhs.accountName == rhs.accountName
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ownerFingerprint)
        hasher.combine(isOwner)
        hasher.combine(zoneOwnerName)
        hasher.combine(accountName)
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let fingerprint = try values.decode(String.self, forKey: .ownerFingerprint)
        let isOwner = try values.decode(Bool.self, forKey: .isOwner)
        let ownerName = try values.decode(String.self, forKey: .zoneOwnerName)
        let accountName = try values.decode(String.self, forKey: .accountName)
        let zoneName = CloudConnectionSharing.zonePrefix + fingerprint.lowercased()
        guard CloudConnectionSharing.fingerprint(forZoneName: zoneName) == fingerprint,
              Self.validAccountNames(owner: ownerName, local: accountName, isOwner: isOwner) else {
            throw DecodingError.dataCorruptedError(forKey: .zoneOwnerName, in: values,
                                                   debugDescription: "Invalid JIKA cloud connection")
        }
        self.ownerFingerprint = fingerprint
        self.isOwner = isOwner
        self.zoneOwnerName = ownerName
        self.accountName = accountName
        ownerKind = try values.decodeIfPresent(PersonalDeviceKind.self, forKey: .ownerKind)
    }

    private static func validAccountNames(owner: String, local: String, isOwner: Bool) -> Bool {
        !owner.isEmpty && !local.isEmpty && isOwner == (owner == CKCurrentUserDefaultName)
            && (isOwner || owner != local)
    }

    var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: CloudConnectionSharing.zonePrefix + ownerFingerprint.lowercased(), ownerName: zoneOwnerName)
    }

    func database(in container: CKContainer) -> CKDatabase {
        isOwner ? container.privateCloudDatabase : container.sharedCloudDatabase
    }

    @MainActor func validate(in container: CKContainer) async throws {
        _ = try await CloudConnectionSharing.withRetry {
            try await validatedDatabase(in: container)
        }
    }

    @MainActor func verifyCurrentAccount(in container: CKContainer) async throws {
        try await CloudConnectionSharing.verifyAccount(accountName, in: container)
    }

    @MainActor func validatedDatabase(in container: CKContainer) async throws -> CKDatabase {
        guard container.containerIdentifier == CloudConnectionSharing.containerIdentifier else {
            throw CloudSignalStoreError.configuration
        }
        try await CloudConnectionSharing.verifyAccount(accountName, in: container)
        let database = database(in: container)
        _ = try await CloudConnectionSharing.privateShare(in: database, zoneID: zoneID, asOwner: isOwner)
        try await CloudConnectionSharing.verifyAccount(accountName, in: container)
        return database
    }
}

@MainActor
enum CloudConnectionSharing {
    nonisolated static let containerIdentifier: String = {
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "JIKACloudKitContainerIdentifier") as? String,
              identifier.hasPrefix("iCloud.") else {
            preconditionFailure("Missing JIKA CloudKit container identifier")
        }
        return identifier
    }()
    fileprivate nonisolated static let zonePrefix = "jika-connection-"
    private static func ownerKind(of share: CKShare) -> PersonalDeviceKind? {
        switch share[CKShare.SystemFieldKey.shareType] as? String {
        case "dev.hideden.jika.mac": .mac
        case "dev.hideden.jika.phone": .phone
        default: nil
        }
    }

    static func prepare(ownerFingerprint: String) async throws -> (CloudSignalLocation, CKShare) {
        guard let result = try await ownerShare(ownerFingerprint: ownerFingerprint, createIfMissing: true) else {
            throw CloudSignalStoreError.configuration
        }
        return result
    }

    static func existing(ownerFingerprint: String) async throws -> (CloudSignalLocation, CKShare)? {
        try await ownerShare(ownerFingerprint: ownerFingerprint, createIfMissing: false)
    }

    private static func ownerShare(ownerFingerprint: String, createIfMissing: Bool) async throws -> (CloudSignalLocation, CKShare)? {
        let name = zonePrefix + ownerFingerprint.lowercased()
        guard fingerprint(forZoneName: name) != nil else { throw CloudSignalStoreError.invalidInvitation }
        let zoneID = CKRecordZone.ID(zoneName: name)
        let container = CKContainer(identifier: containerIdentifier)
        let database = container.privateCloudDatabase

        return try await withRetry {
            try await checkAccount(in: container)
            let accountName = try await container.userRecordID().recordName
            guard let location = CloudSignalLocation(zoneID: zoneID, isOwner: true, accountName: accountName) else {
                throw CloudSignalStoreError.configuration
            }
            do {
                _ = try await database.recordZone(for: zoneID)
            } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem || error.code == .userDeletedZone {
                guard createIfMissing else {
                    try await verifyAccount(accountName, in: container)
                    return nil
                }
                _ = try await database.save(CKRecordZone(zoneID: zoneID))
            }
            try await verifyAccount(accountName, in: container)

            let share: CKShare
            if let existing = try await fetchShare(in: database, zoneID: zoneID) {
                share = existing
            } else {
                guard createIfMissing else {
                    try await verifyAccount(accountName, in: container)
                    return nil
                }
                let newShare = CKShare(recordZoneID: zoneID)
                newShare.publicPermission = .none
                newShare[CKShare.SystemFieldKey.title] = L("connection.notification.title")
                newShare[CKShare.SystemFieldKey.shareType] = SessionModel.Role.current == .mac
                    ? "dev.hideden.jika.mac" : "dev.hideden.jika.phone"
                do {
                    guard let saved = try await database.save(newShare) as? CKShare else {
                        throw CloudSignalStoreError.configuration
                    }
                    share = saved
                } catch let error as CKError where error.code == .alreadyShared {
                    guard let existing = try await fetchShare(in: database, zoneID: zoneID) else { throw error }
                    share = existing
                }
            }
            try requirePrivateShare(share, asOwner: true)
            try await verifyAccount(accountName, in: container)
            return (location, share)
        }
    }

    static func accept(_ metadata: CKShare.Metadata) async throws -> CloudSignalLocation {
        let recordID = metadata.share.recordID
        guard metadata.containerIdentifier == containerIdentifier,
              recordID.recordName == CKRecordNameZoneWideShare,
              fingerprint(forZoneName: recordID.zoneID.zoneName) != nil,
              metadata.share.publicPermission == .none,
              metadata.participantRole == .privateUser,
              metadata.participantPermission == .readWrite,
              metadata.participantStatus == .pending || metadata.participantStatus == .accepted else {
            throw CloudSignalStoreError.invalidInvitation
        }
        let container = CKContainer(identifier: containerIdentifier)
        let accountName = try await withRetry {
            try await checkAccount(in: container)
            return try await container.userRecordID().recordName
        }
        let share = try await withRetry {
            try await verifyAccount(accountName, in: container)
            if metadata.participantStatus == .accepted { return metadata.share }
            return try await container.accept(metadata)
        }
        let acceptedZoneID = share.recordID.zoneID
        let ownerName = acceptedZoneID.ownerName == CKCurrentUserDefaultName
            ? metadata.ownerIdentity.userRecordID?.recordName : acceptedZoneID.ownerName
        guard share.recordID.recordName == recordID.recordName,
              acceptedZoneID.zoneName == recordID.zoneID.zoneName,
              let ownerName, !ownerName.isEmpty, ownerName != accountName,
              recordID.zoneID.ownerName == CKCurrentUserDefaultName || recordID.zoneID.ownerName == ownerName,
              var location = CloudSignalLocation(
                zoneID: CKRecordZone.ID(zoneName: acceptedZoneID.zoneName, ownerName: ownerName),
                isOwner: false, accountName: accountName
              ) else { throw CloudSignalStoreError.invalidInvitation }
        try await location.validate(in: container)
        location.ownerKind = ownerKind(of: share)
        return location
    }

    static func availableConnections() async throws -> [CloudSignalLocation] {
        let container = CKContainer(identifier: containerIdentifier)
        return try await withRetry {
            try await checkAccount(in: container)
            let accountName = try await container.userRecordID().recordName
            let zones = try await container.sharedCloudDatabase.allRecordZones()
            var locations: [CloudSignalLocation] = []
            for zone in zones {
                guard var location = CloudSignalLocation(zoneID: zone.zoneID, isOwner: false, accountName: accountName) else {
                    continue
                }
                do {
                    let share = try await privateShare(in: container.sharedCloudDatabase, zoneID: location.zoneID, asOwner: false)
                    location.ownerKind = ownerKind(of: share)
                    locations.append(location)
                } catch CloudSignalStoreError.sharedUnavailable {
                    continue
                }
            }
            try await verifyAccount(accountName, in: container)
            return locations
        }
    }

    fileprivate nonisolated static func fingerprint(forZoneName name: String) -> String? {
        guard name.hasPrefix(zonePrefix) else { return nil }
        let value = name.dropFirst(zonePrefix.count)
        guard value.utf8.count == 32, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return value.uppercased()
    }

    static func checkAccount(in container: CKContainer) async throws {
        switch try await container.accountStatus() {
        case .available: return
        case .noAccount: throw CloudSignalStoreError.account
        case .restricted: throw CloudSignalStoreError.restricted
        default: throw CloudSignalStoreError.network(retryAfter: 30)
        }
    }

    fileprivate static func verifyAccount(_ accountName: String, in container: CKContainer) async throws {
        guard try await container.userRecordID().recordName == accountName else {
            throw CloudSignalStoreError.sharedAccountChanged
        }
        try Task.checkCancellation()
    }

    fileprivate static func privateShare(in database: CKDatabase, zoneID: CKRecordZone.ID, asOwner: Bool) async throws -> CKShare {
        do {
            guard let share = try await fetchShare(in: database, zoneID: zoneID) else {
                throw CloudSignalStoreError.sharedUnavailable
            }
            try requirePrivateShare(share, asOwner: asOwner)
            return share
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .permissionFailure || error.code == .userDeletedZone {
            throw CloudSignalStoreError.sharedUnavailable
        }
    }

    private static func fetchShare(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws -> CKShare? {
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            guard let share = try await database.record(for: id) as? CKShare else {
                throw CloudSignalStoreError.configuration
            }
            return share
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private static func requirePrivateShare(_ share: CKShare, asOwner: Bool) throws {
        guard share.publicPermission == .none else { throw CloudSignalStoreError.sharedUnavailable }
        if !asOwner {
            guard let participant = share.currentUserParticipant,
                  participant.role == .privateUser,
                  participant.acceptanceStatus == .accepted,
                  participant.permission == .readWrite else { throw CloudSignalStoreError.sharedUnavailable }
        }
    }

    static func withRetry<T>(_ operation: () async throws -> T) async throws -> T {
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch let outer as CKError {
                try Task.checkCancellation()
                let error = (outer.code == .partialFailure && outer.partialErrorsByItemID?.count == 1)
                    ? (outer.partialErrorsByItemID?.values.first as? CKError ?? outer) : outer
                switch error.code {
                case .serverRecordChanged, .networkUnavailable, .networkFailure, .serviceUnavailable,
                     .requestRateLimited, .zoneBusy, .accountTemporarilyUnavailable:
                    let network = error.code == .networkFailure || error.code == .networkUnavailable
                    let delay = max(error.retryAfterSeconds ?? 0, 0.5 * pow(2, Double(retries)))
                    guard retries < 3, delay <= 15 else {
                        throw network ? CloudSignalStoreError.network(retryAfter: max(15, delay))
                                      : CloudSignalStoreError.busy(retryAfter: max(30, delay))
                    }
                    retries += 1
                    try await Task.sleep(for: .seconds(delay))
                case .operationCancelled: throw CancellationError()
                case .notAuthenticated: throw CloudSignalStoreError.account
                case .missingEntitlement, .permissionFailure, .badContainer, .badDatabase: throw CloudSignalStoreError.configuration
                case .quotaExceeded: throw CloudSignalStoreError.storage
                default: throw CloudSignalStoreError.service(error.localizedDescription)
                }
            }
        }
    }
}
