import Foundation
import Security

/// The extension has access only to its own group. The main app retains its
/// original private group as the default for pairing and all other secrets.
enum TerminalPreviewKeyStore {
    typealias Key = TerminalNotificationPreview.Key
    private static let service = "jika.terminal.preview.keys.v1"

    private static func query(_ id: Data?) -> [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "JIKATerminalPreviewGroup") as? String,
              group.hasSuffix(".terminal-preview"), !group.contains("$") else { return nil }
        var fields: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: false
        ]
        if let id { fields[kSecAttrAccount as String] = id.base64EncodedString() }
        return fields
    }

    static func read(_ id: Data) -> Key? {
        guard id.count == 32, var item = query(id) else { return nil }
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(Key.self, from: data)
    }

    #if !JIKA_NOTIFICATION_EXTENSION
    static func preferenceKey(for registration: UUID) -> String {
        "terminal.notifications.v1." + registration.uuidString
    }

    // A new registration of the same public identity is still a new trust decision.
    static func retire(registration: UUID, defaults: UserDefaults) {
        let preference = preferenceKey(for: registration)
        if let saved = defaults.string(forKey: preference), let subscription = UUID(uuidString: saved) {
            remove(subscription)
        }
        defaults.removeObject(forKey: preference)
    }

    static func prepare(subscription: UUID, verifier: Data) -> Key? {
        guard verifier.count == 32 else { return nil }
        let id = TerminalNotificationPreview.keyID(for: subscription)
        if let current = read(id) {
            guard current.macVerifier == verifier, current.publicKey != nil else { return nil }
            return current
        }
        let key = Key(macVerifier: verifier)
        guard var item = query(id), let data = try? JSONEncoder().encode(key) else { return nil }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = data
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return nil }
        return key
    }

    static func remove(_ subscription: UUID) {
        guard let item = query(TerminalNotificationPreview.keyID(for: subscription)) else { return }
        SecItemDelete(item as CFDictionary)
    }
    #endif
}
