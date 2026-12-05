import Foundation
import Security

/// The app's data-protection Keychain is the source of truth, including for empty records.
@MainActor
struct ProtectedTrustStore {
    private struct Record {
        let data: Data
        let revision: Data
    }

    private let service: String
    private var memory: Memory?

    init(service: String) {
        self.service = service
    }

    // Explicitly injected identities and test suites share state without touching a user's Keychain.
    private final class Memory {
        var records: [String: [String: Record]] = [:]
    }
    private static let suites = NSMapTable<UserDefaults, Memory>(keyOptions: [.weakMemory, .objectPointerPersonality],
                                                                 valueOptions: .strongMemory)

    static func testing(defaults: UserDefaults, namespace: String) -> Self {
        let memory = suites.object(forKey: defaults) ?? Memory()
        suites.setObject(memory, forKey: defaults)
        var store = Self(service: namespace)
        store.memory = memory
        return store
    }

    func read(account: String, initial: () throws -> Data) throws -> Data {
        try update(account: account, initial: initial) { $0 }
    }

    /// Retry against the committed revision if another instance changed the record.
    /// The caller's transform must be safe to repeat.
    func update(account: String, initial: () throws -> Data, _ transform: (Data) throws -> Data) throws -> Data {
        for _ in 0..<8 {
            let stored = try load(account)
            let current = try stored?.data ?? initial()
            let updated = try transform(current)
            if stored != nil, current == updated { return current }
            let record = Record(data: updated, revision: Data(UUID().uuidString.utf8))
            if try commit(record, account: account, replacing: stored?.revision) { return updated }
        }
        throw PairingError.keychain(errSecNotAvailable)
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: true, kSecAttrSynchronizable as String: false]
    }

    private func load(_ account: String) throws -> Record? {
        if let memory { return memory.records[service]?[account] }
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        lookup[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw PairingError.keychain(status) }
        guard let item = result as? [String: Any], let data = item[kSecValueData as String] as? Data,
              let revision = item[kSecAttrGeneric as String] as? Data, !revision.isEmpty else {
            throw PairingError.keychain(errSecDecode)
        }
        return Record(data: data, revision: revision)
    }

    private func commit(_ record: Record, account: String, replacing revision: Data?) throws -> Bool {
        if let memory {
            guard memory.records[service]?[account]?.revision == revision else { return false }
            memory.records[service, default: [:]][account] = record
            return true
        }
        var item = query(account)
        let values: [String: Any] = [kSecValueData as String: record.data, kSecAttrGeneric as String: record.revision]
        let status: OSStatus
        if let revision {
            item[kSecAttrGeneric as String] = revision
            status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound { return false }
        } else {
            item.merge(values) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem { return false }
        }
        guard status == errSecSuccess else { throw PairingError.keychain(status) }
        return true
    }
}
