import SwiftUI

struct MacDashboardToolbarButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        return configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(configuration.role == .destructive ? JIKAStyle.danger : JIKAStyle.ink)
            .padding(.horizontal, 12).frame(height: 28)
            .background(JIKAStyle.raised, in: shape)
            .overlay { shape.strokeBorder(JIKAStyle.separator).allowsHitTesting(false) }
            .opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.45)
    }
}

extension View {
    func dashboardSurface() -> some View {
        background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(JIKAStyle.separator)
                    .allowsHitTesting(false)
            }
    }
}
