import Combine
import Foundation

enum TerminalFontFamily: String, CaseIterable, Codable, Sendable {
    case menlo, monaco, courier

    var title: String {
        switch self {
        case .menlo: "Menlo"
        case .monaco: "Monaco"
        case .courier: "Courier New"
        }
    }

    var css: String {
        switch self {
        case .menlo: "Menlo, monospace"
        case .monaco: "Monaco, Menlo, monospace"
        case .courier: "'Courier New', Courier, monospace"
        }
    }
}

enum TerminalCursorStyle: String, CaseIterable, Codable, Sendable {
    case block, underline, bar

    var title: String {
        switch self {
        case .block: L("terminal.cursor.block")
        case .underline: L("terminal.cursor.underline")
        case .bar: L("terminal.cursor.bar")
        }
    }
}

enum TerminalTheme: String, CaseIterable, Codable, Sendable {
    case jika, basic, pro, homebrew, solarizedDark, solarizedLight

    var title: String {
        switch self {
        case .jika: "JIKA"
        case .basic: "Basic"
        case .pro: "Pro"
        case .homebrew: "Homebrew"
        case .solarizedDark: "Solarized Dark"
        case .solarizedLight: "Solarized Light"
        }
    }

    var foreground: String {
        switch self {
        case .jika: "#e3e9e8"
        case .basic: "#1d1d1f"
        case .pro: "#f2f2f2"
        case .homebrew: "#64ff66"
        case .solarizedDark: "#839496"
        case .solarizedLight: "#586e75"
        }
    }

    var background: String {
        switch self {
        case .jika: "#101416"
        case .basic: "#ffffff"
        case .pro, .homebrew: "#000000"
        case .solarizedDark: "#002b36"
        case .solarizedLight: "#fdf6e3"
        }
    }

    // ANSI slots 0–7 followed by their bright counterparts (8–15).
    var ansi: [String] {
        switch self {
        case .jika:
            ["#2e3436", "#cc0000", "#4e9a06", "#c4a000", "#3465a4", "#75507b", "#06989a", "#d3d7cf",
             "#555753", "#ef2929", "#8ae234", "#fce94f", "#729fcf", "#ad7fa8", "#34e2e2", "#eeeeec"]
        case .basic:
            ["#000000", "#991b1b", "#176b35", "#825c00", "#1348a1", "#842383", "#066b74", "#ababab",
             "#626262", "#b52c2c", "#208043", "#956e0c", "#2059b8", "#9d3097", "#137b85", "#d7d7d7"]
        case .pro, .homebrew:
            ["#000000", "#c23621", "#25bc24", "#adad27", "#4987e5", "#d338d3", "#33bbc8", "#cbcccd",
             "#818383", "#fc391f", "#31e722", "#eaec23", "#629deb", "#f65af6", "#5bffd8", "#ffffff"]
        case .solarizedDark, .solarizedLight:
            ["#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
             "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3"]
        }
    }
}

struct TerminalAppearance: Codable, Equatable, Sendable {
    static let fontSizeRange = 4...32
    static let opacityRange = 20...100
    static let scrollbackRange = 0...100_000

    static let standard = TerminalAppearance()
    var fontSize = 13
    var foreground = TerminalTheme.jika.foreground
    var background = TerminalTheme.jika.background
    var theme = TerminalTheme.jika
    var fontFamily = TerminalFontFamily.menlo
    var backgroundOpacity = 100
    var scrollback = 10_000
    var cursorStyle = TerminalCursorStyle.block
    var cursorBlink = true
    var optionAsMeta = false
    var visualBell = false

    var isValid: Bool {
        Self.fontSizeRange.contains(fontSize) && Self.opacityRange.contains(backgroundOpacity) &&
        Self.scrollbackRange.contains(scrollback) && Self.validColor(foreground) && Self.validColor(background)
    }

    mutating func selectTheme(_ theme: TerminalTheme) {
        self.theme = theme
        foreground = theme.foreground
        background = theme.background
    }

    mutating func copyColors(from other: Self) {
        theme = other.theme
        foreground = other.foreground
        background = other.background
    }

    func normalized() -> Self {
        var result = self
        result.fontSize = min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        result.backgroundOpacity = min(max(backgroundOpacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
        result.scrollback = min(max(scrollback, Self.scrollbackRange.lowerBound), Self.scrollbackRange.upperBound)
        result.foreground = Self.validColor(foreground) ? foreground.lowercased() : theme.foreground
        result.background = Self.validColor(background) ? background.lowercased() : theme.background
        return result
    }

    private static func validColor(_ value: String) -> Bool {
        value.utf8.count == 7 && value.first == "#" && value.dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

@MainActor
final class TerminalProfileStore: ObservableObject {
    static let shared = TerminalProfileStore(defaults: .standard)
    @Published private(set) var profile: TerminalAppearance
    @Published private(set) var inlineImagesEnabled: Bool
    private let defaults: UserDefaults
    private static let storageKey = "terminal.appearance.profile"
    private static let inlineImagesKey = "terminal.inlineImages.enabled"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        inlineImagesEnabled = defaults.bool(forKey: Self.inlineImagesKey)
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(TerminalAppearance.self, from: data) {
            profile = saved.normalized()
        } else {
            var legacy = TerminalAppearance.standard
            if let size = defaults.object(forKey: "terminal.appearance.fontSize") as? Int { legacy.fontSize = size }
            if let foreground = defaults.string(forKey: "terminal.appearance.foreground") { legacy.foreground = foreground }
            if let background = defaults.string(forKey: "terminal.appearance.background") { legacy.background = background }
            profile = legacy.normalized()
        }
    }

    func setInlineImagesEnabled(_ enabled: Bool) {
        guard inlineImagesEnabled != enabled else { return }
        defaults.set(enabled, forKey: Self.inlineImagesKey)
        inlineImagesEnabled = enabled
    }

    func save(_ value: TerminalAppearance) {
        let next = value.normalized()
        guard next != profile, let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.storageKey)
        profile = next
    }
}
