import Foundation

enum HotspotDirectConnectionPreference {
    static let key = "connection.hotspotDirect"

    static var isEnabled: Bool { isEnabled(in: .standard) }

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
}
