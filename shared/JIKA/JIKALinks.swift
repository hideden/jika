import Foundation

/// Pages on the official site. The Japanese pages live at the root, the English ones under `/en/`.
enum JIKALinks {
    /// Home page: what JIKA is, where to get the Mac app, and how to reach support.
    static func site(for locale: Locale = .current) -> URL { page("", for: locale) }

    /// How to set up and use each tool. The settings and the Mac's Help menu open it as "Help & Support".
    static func docs(for locale: Locale = .current) -> URL { page("docs/", for: locale) }

    static func privacy(for locale: Locale = .current) -> URL { page("privacy/", for: locale) }

    static func signalPrivacy(for locale: Locale = .current) -> URL { page("privacy/#signal", for: locale) }

    private static func page(_ path: String, for locale: Locale) -> URL {
        let prefix = locale.language.languageCode == .japanese ? "" : "en/"
        return URL(string: "https://jika.hideden.dev/" + prefix + path)!
    }
}
