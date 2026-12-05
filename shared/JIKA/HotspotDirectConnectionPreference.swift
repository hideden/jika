import Foundation

enum HotspotDirectConnectionPreference {
    static let key = ConnectionRoute.hotspot.preferenceKey

    static var isEnabled: Bool { isEnabled(in: .standard) }

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        ConnectionRoute.hotspot.isEnabled(in: defaults)
    }
}
