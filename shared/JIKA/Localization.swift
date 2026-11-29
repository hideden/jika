import Foundation

enum JIKABrand {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "JIKA"
}

/// Use the app's selected language for strings created outside of SwiftUI.
func L(_ value: String.LocalizationValue) -> String {
    String(localized: value)
}
