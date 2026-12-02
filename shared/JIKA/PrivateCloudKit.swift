import CloudKit
import Foundation

@MainActor
enum PrivateCloudKit {
    nonisolated static let containerIdentifier: String = {
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "JIKACloudKitContainerIdentifier") as? String,
              identifier.hasPrefix("iCloud.") else {
            preconditionFailure("Missing JIKA CloudKit container identifier")
        }
        return identifier
    }()

    static func checkAccount(in container: CKContainer) async throws {
        switch try await container.accountStatus() {
        case .available: return
        case .noAccount: throw CloudSignalStoreError.account
        case .restricted: throw CloudSignalStoreError.restricted
        default: throw CloudSignalStoreError.network(retryAfter: 30)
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
