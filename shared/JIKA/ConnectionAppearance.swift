import SwiftUI

struct ConnectionGlyph: View {
    let systemName: String
    let tint: Color
    let size: CGFloat
    private let fill: Color
    private let border: Color

    init(systemName: String, tint: Color, size: CGFloat = 32) {
        self.systemName = systemName
        self.size = size
        self.tint = tint
        fill = tint.opacity(0.09)
        border = tint.opacity(0.17)
    }

    init(systemName: String, connected: Bool, size: CGFloat = 44) {
        self.systemName = systemName
        self.size = size
        tint = connected ? JIKAStyle.accentText : JIKAStyle.muted
        fill = connected ? JIKAStyle.accentSoft : JIKAStyle.raised
        border = connected ? JIKAStyle.accentLine : JIKAStyle.separator
    }

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.51, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(fill, in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
                    .strokeBorder(border, lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

struct ConnectionSectionTitle: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JIKAStyle.accent)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(JIKAStyle.ink)
        }
        .textCase(nil)
        .accessibilityAddTraits(.isHeader)
    }
}

struct ConnectionToolLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon
                .font(.body.weight(.semibold))
                .foregroundStyle(JIKAStyle.accent)
                .frame(width: 34, height: 34)
                .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            configuration.title
                .font(.body.weight(.semibold))
                .foregroundStyle(JIKAStyle.ink)
            Spacer(minLength: 6)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(JIKAStyle.muted)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}
