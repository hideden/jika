import SwiftUI

/// The system paste control authorizes only an explicit paste from the user.
struct ExchangePasteButton: View {
    let identifier: String
    let onPaste: (String) -> Void

    var body: some View {
        #if os(iOS)
        PhonePasteButton(identifier: identifier, onPaste: onPaste)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
        #else
        PasteButton(payloadType: String.self) { values in
            if let value = values.first { onPaste(value) }
        }
        .buttonStyle(JIKAPrimaryButtonStyle())
        .accessibilityIdentifier(identifier)
        #endif
    }
}

#if os(iOS)
struct ViewerMenuPasteButton: View {
    let identifier: String
    let onPaste: (String) -> Void

    var body: some View {
        PhonePasteButton(identifier: identifier, menuStyle: true, onPaste: onPaste)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .padding(.horizontal, 12)
    }
}

private struct PhonePasteButton: UIViewRepresentable {
    let identifier: String
    var menuStyle = false
    let onPaste: (String) -> Void

    final class PasteTarget: UIView {
        let control: UIPasteControl
        var onPaste: ((String) -> Void)?

        init(menuStyle: Bool) {
            let configuration = UIPasteControl.Configuration()
            configuration.displayMode = .iconAndLabel
            configuration.cornerStyle = .fixed
            configuration.cornerRadius = JIKAStyle.buttonRadius
            configuration.baseForegroundColor = menuStyle ? .label : UIColor(JIKAStyle.primaryButtonInk)
            configuration.baseBackgroundColor = menuStyle ? .secondarySystemFill : UIColor(JIKAStyle.primaryButtonFill)
            control = UIPasteControl(configuration: configuration)
            super.init(frame: .zero)
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
            control.target = self
            control.layer.cornerRadius = JIKAStyle.buttonRadius
            control.layer.cornerCurve = .continuous
            control.layer.borderColor = UIColor(JIKAStyle.accentLine)
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).cgColor
            addSubview(control)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            control.frame = bounds
        }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let onPaste, let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String else { return }
                Task { @MainActor in
                    guard let self, self.window != nil, self.isUserInteractionEnabled else { return }
                    onPaste(text)
                }
            }
        }
    }

    func makeUIView(context: Context) -> PasteTarget { PasteTarget(menuStyle: menuStyle) }

    func updateUIView(_ view: PasteTarget, context: Context) {
        let light = context.environment.colorScheme == .light
        view.overrideUserInterfaceStyle = light ? .light : .dark
        view.control.layer.borderWidth = light && !menuStyle ? 1 : 0
        view.onPaste = onPaste
        view.control.accessibilityIdentifier = identifier
        view.isUserInteractionEnabled = context.environment.isEnabled
        view.control.target = context.environment.isEnabled ? view : nil
    }
}
#endif
