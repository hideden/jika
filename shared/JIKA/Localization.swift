import Foundation

enum JIKABrand {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "JIKA"
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
}

/// Use the app's selected language for strings created outside of SwiftUI.
func L(_ value: String.LocalizationValue) -> String {
    String(localized: value)
}
