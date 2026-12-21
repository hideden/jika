import SwiftUI

enum JIKAAppearance: String, CaseIterable {
    case system, light, dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum JIKAStyle {
    static let appearancePreferenceKey = "jika.appearance.scheme"
    static let canvas = color(light: 0xF3F4F1, dark: 0x0B0E0D)
    static let browserStartBackground = color(light: 0xE7E8EA, dark: 0x252729)
    static let sidebar = color(light: 0xE9EBE7, dark: 0x101312)
    static let surface = color(light: 0xFFFFFF, dark: 0x141817)
    static let raised = color(light: 0xECEEEA, dark: 0x1C2120)
    static let ink = color(light: 0x0E1411, dark: 0xEEF2F0)
    static let muted = color(light: 0x515B56, dark: 0xA2ABA7)
    static let tertiary = color(light: 0x667069, dark: 0x8A948F)
    static let accent = color(light: 0x1FA855, dark: 0x72EC7A)
    static let accentText = color(light: 0x0D7137, dark: 0x72EC7A)
    static let accentSoft = color(light: 0x16964A, dark: 0x72EC7A, lightAlpha: 0.11, darkAlpha: 0.12)
    static let accentLine = color(light: 0x16964A, dark: 0x72EC7A, lightAlpha: 0.30, darkAlpha: 0.32)
    static let separator = color(light: 0x0C1410, dark: 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.08)
    static let separatorStrong = color(light: 0x0C1410, dark: 0xFFFFFF, lightAlpha: 0.18, darkAlpha: 0.16)
    static let danger = color(light: 0xC4301F, dark: 0xFF6B5E)
    static let dangerSoft = color(light: 0xC4301F, dark: 0xFF6B5E, lightAlpha: 0.09, darkAlpha: 0.13)
    static let warning = color(light: 0x8F5F08, dark: 0xF2B94B)
    static let terminalBackground = Color(.sRGB, red: 17 / 255, green: 20 / 255, blue: 22 / 255)
    static let sessionToolbar = Color(.sRGB, red: 22 / 255, green: 26 / 255, blue: 25 / 255)
    static let brandGreen = Color(.sRGB, red: 114 / 255, green: 236 / 255, blue: 122 / 255)
    // An opaque fill keeps the action readable even over a custom terminal background.
    static let primaryButtonFill = color(light: 0x0D7137, dark: 0x72EC7A)
    static let primaryButtonInk = color(light: 0xFFFFFF, dark: 0x062A10)
    /// A latched modifier key. Matches --kb-accent / --kb-on-accent in terminal-keyboard-layout.css.
    static let latchedKeyFill = color(light: 0xDBEADF, dark: 0x72EC7A)
    static let latchedKeyInk = color(light: 0x0D7137, dark: 0x062A10)
    // Access that lets a peer change this Mac stands apart from view-only access.
    static let controlGrantFill = color(light: 0x0D7137, dark: 0x72EC7A)
    static let controlGrantInk = color(light: 0xFFFFFF, dark: 0x062A10)

    #if os(macOS)
    static let primaryBackground = color(light: 0x0E1411, dark: 0x72EC7A)
    static let primaryForeground = color(light: 0x72EC7A, dark: 0x062A10)
    static let cardRadius: CGFloat = 12
    static let buttonRadius: CGFloat = 8
    static let insetRadius: CGFloat = 6
    static let smallRadius: CGFloat = 4
    #else
    static let specialKeyFill = color(light: 0xD9DED9, dark: 0x333A37)
    static let keyboardControlFill = color(light: 0xD5E9DB, dark: 0x284536)
    static let keyboardControlInk = color(light: 0x29583B, dark: 0xBDE8CA)
    static let cardRadius: CGFloat = 22
    static let buttonRadius: CGFloat = 14
    static let insetRadius: CGFloat = 10
    static let smallRadius: CGFloat = 6
    #endif

    private static func color(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        })
        #else
        return Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let rgb = isDark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        })
        #endif
    }
}

struct JIKAAppearancePicker: View {
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appearance = JIKAAppearance.system
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        title
                        Spacer(minLength: 0)
                        choices.fixedSize(horizontal: true, vertical: false)
                    }
                    stacked
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 6) {
            title
            choices
        }
    }

    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: "circle.lefthalf.filled").foregroundStyle(.tint).accessibilityHidden(true)
            Text("terminal.theme").fixedSize(horizontal: true, vertical: false)
        }
    }

    private var choices: some View {
        Picker("terminal.theme", selection: $appearance) {
            Text("appearance.auto").tag(JIKAAppearance.system)
            Text("appearance.light").tag(JIKAAppearance.light)
            Text("appearance.dark").tag(JIKAAppearance.dark)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .accessibilityHint("appearance.auto.hint")
        .accessibilityIdentifier("appearance.scheme")
    }
}

/// Monochrome silhouette of the prompt and J for the macOS menu bar.
struct JIKAMark: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / 100
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
        }
        var mark = Path()
        mark.move(to: point(13, 29))
        mark.addLine(to: point(34, 47))
        mark.addLine(to: point(13, 65))
        mark.move(to: point(67, 25))
        mark.addLine(to: point(74, 25))
        mark.addQuadCurve(to: point(80, 31), control: point(80, 25))
        mark.addLine(to: point(80, 60))
        mark.addQuadCurve(to: point(66, 74), control: point(80, 74))
        mark.addLine(to: point(47, 74))
        return mark.strokedPath(StrokeStyle(lineWidth: 11 * scale, lineCap: .round, lineJoin: .round))
    }
}

struct JIKABrandBadge: View {
    var size: CGFloat = 28

    var body: some View {
        Image(decorative: "JIKABadge").resizable().scaledToFit().frame(width: size, height: size)
    }
}

extension DisclosureGroup {
    /// On macOS the standard disclosure only reacts to clicks on the chevron.
    func clickableHeader(insets: EdgeInsets = EdgeInsets()) -> some View {
        #if os(macOS)
        disclosureGroupStyle(MacDisclosureStyle(insets: insets))
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct MacDisclosureStyle: DisclosureGroupStyle {
    let insets: EdgeInsets
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
                        .font(.caption.weight(.bold))
                        .frame(width: 8)
                        .accessibilityHidden(true)
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 24)
                .padding(insets)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? L("disclosure.expanded") : L("disclosure.collapsed.state"))

            if configuration.isExpanded {
                VStack(alignment: .leading, spacing: 8) { configuration.content }
                    .padding(.leading, 12)
            }
        }
    }
}
#endif

struct JIKAPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    #if os(macOS)
    var toolbar = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius)
        configuration.label
            #if os(macOS)
            .font(toolbar ? .system(size: 13, weight: .semibold) : .body.bold())
            .padding(.horizontal, toolbar ? 12 : 16)
            .frame(minHeight: 28)
            #else
            .font(.callout.bold())
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            #endif
            .foregroundStyle(JIKAStyle.primaryButtonInk)
            .background(JIKAStyle.primaryButtonFill, in: shape)
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
    }
}

struct JIKASecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            #if os(iOS)
            .font(.callout.weight(.semibold))
            #else
            .font(.body.weight(.medium))
            #endif
            .foregroundStyle(configuration.role == .destructive ? JIKAStyle.danger : JIKAStyle.ink)
            .padding(.horizontal, 14)
            #if os(iOS)
            .frame(minHeight: 52)
            .background(configuration.role == .destructive ? JIKAStyle.dangerSoft : JIKAStyle.raised,
                        in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
            #else
            .frame(minHeight: 28)
            .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
            #endif
            .overlay { RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius).strokeBorder(JIKAStyle.separator) }
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}
