import Foundation

enum GuestCursorMode: String, CaseIterable, Sendable {
    case embedded, local
}

enum ScreenCursorPreferences {
    static let key = "screen.cursor.mode"
    static let didChange = Notification.Name("jika.screenCursorDidChange")

    static func mode(in defaults: UserDefaults = .standard) -> GuestCursorMode {
        defaults.string(forKey: key).flatMap(GuestCursorMode.init(rawValue:)) ?? .embedded
    }

    static func save(_ mode: GuestCursorMode, in defaults: UserDefaults = .standard) {
        guard Self.mode(in: defaults) != mode else { return }
        defaults.set(mode.rawValue, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
