import SwiftUI

struct RegistrationMethodPicker: View {
    var qrTitle: LocalizedStringKey = "qr.code.title"
    var selected: KeyRegistrationMethod?
    let select: (KeyRegistrationMethod) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
        layout {
            choice(qrTitle, image: "qrcode.viewfinder", method: .qr)
            choice("invitation.code.title", image: "doc.on.clipboard", method: .code)
        }
        .padding(3)
        .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: 11))
    }

    private func choice(_ title: LocalizedStringKey, image: String, method: KeyRegistrationMethod) -> some View {
        Button { select(method) } label: {
            Label(title, systemImage: image)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected == method ? JIKAStyle.accentText : JIKAStyle.muted)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(selected == method ? JIKAStyle.surface : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == method ? .isSelected : [])
        .accessibilityIdentifier(method == .qr ? "push.registration.method.qr" : "push.registration.method.code")
    }
}
