import Foundation
import WebKit

@MainActor
enum BrowserWebsiteStore {
    private static let pendingKey = "browser.retiredWebsiteStores.v1"
    // WebKit raises an Objective-C exception for the all-zero UUID.
    private static let invalidIdentifier = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private static var removing: Set<UUID> = []

    static func dataStore(for identifier: UUID?) -> WKWebsiteDataStore {
        guard let identifier, identifier != invalidIdentifier else { return .nonPersistent() }
        return WKWebsiteDataStore(forIdentifier: identifier)
    }

    // WebKit can reuse a previous server trust decision even after all proxy
    // connections close. Never share a website data store across trust policies.
    private static func profileKey(_ registration: UUID) -> String { "browser.ca.profiles." + registration.uuidString }

    static func profile(for scope: BrowserTabStore, enabled: [String]) -> UUID {
        guard !enabled.isEmpty else { return scope.registration }
        let key = profileKey(scope.registration)
        var profiles = scope.defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let policy = enabled.sorted().joined(separator: ",")
        if let value = profiles[policy], let id = UUID(uuidString: value), id != invalidIdentifier { return id }
        let id = UUID()
        profiles[policy] = id.uuidString
        scope.defaults.set(profiles, forKey: key)
        return id
    }

    static func profiles(for registration: UUID, defaults: UserDefaults) -> [UUID] {
        let profiles = defaults.dictionary(forKey: profileKey(registration)) as? [String: String] ?? [:]
        return [registration] + profiles.values.compactMap(UUID.init(uuidString:))
    }

    static func retire(_ identifier: UUID, defaults: UserDefaults) {
        BrowserLocalGateway.retire(identifier)
        BrowserAuthorities.forget(identifier, defaults: defaults)
        BrowserTabStore(registration: identifier, defaults: defaults).forget()
        var pending = Set(defaults.stringArray(forKey: pendingKey) ?? [])
        pending.formUnion(profiles(for: identifier, defaults: defaults).map(\.uuidString))
        defaults.removeObject(forKey: profileKey(identifier))
        defaults.set(Array(pending), forKey: pendingKey)
        resumeRemoval(in: defaults)
    }

    static func resumeRemoval(in defaults: UserDefaults) {
        for value in defaults.stringArray(forKey: pendingKey) ?? [] {
            guard let identifier = UUID(uuidString: value), identifier != invalidIdentifier,
                  removing.insert(identifier).inserted else { continue }
            Task {
                defer { removing.remove(identifier) }
                // Clear this registration's data even if a dismissed browser still holds the store.
                // Keep the pending ID for the next launch if WebKit cannot remove it yet.
                await dataStore(for: identifier).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                            modifiedSince: .distantPast)
                do { try await WKWebsiteDataStore.remove(forIdentifier: identifier) }
                catch { return }
                var pending = defaults.stringArray(forKey: pendingKey) ?? []
                pending.removeAll { $0 == value }
                if pending.isEmpty { defaults.removeObject(forKey: pendingKey) }
                else { defaults.set(pending, forKey: pendingKey) }
            }
        }
    }
}
