import Foundation
#if os(iOS)
import UIKit
#endif

enum DeviceDisplayName {
    static let preferenceKey = "device.displayName"
    static let didChange = Notification.Name("jika.deviceDisplayNameDidChange")

    @MainActor static var systemName: String {
        #if os(iOS)
        return normalized(UIDevice.current.name) ?? "iPhone"
        #else
        return Host.current().localizedName.flatMap(normalized) ?? "Mac"
        #endif
    }

    @MainActor static var current: String {
        #if os(iOS)
        return customName(in: .standard) ?? systemName
        #else
        return systemName
        #endif
    }

    static func customName(in defaults: UserDefaults) -> String? {
        (defaults.object(forKey: preferenceKey) as? String).flatMap(normalized)
    }

    @MainActor static func save(_ draft: String, in defaults: UserDefaults = .standard) {
        let name = normalized(draft)
        guard name != customName(in: defaults) else { return }
        if let name {
            defaults.set(name, forKey: preferenceKey)
        } else {
            defaults.removeObject(forKey: preferenceKey)
        }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    static func normalized(_ input: String) -> String? {
        let excluded = CharacterSet.controlCharacters.union(.newlines)
        let clean = String(input.unicodeScalars.filter { !excluded.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var name = ""
        for character in clean {
            guard name.utf8.count + String(character).utf8.count <= 96 else { break }
            name.append(character)
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
