import SwiftUI

/// The system paste control authorizes only an explicit paste from the user.
struct ExchangePasteButton: View {
    let identifier: String
    let onPaste: (String) -> Void

    var body: some View {
        #if os(iOS)
        PhoneExchangePasteButton(identifier: identifier, onPaste: onPaste)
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
private struct PhoneExchangePasteButton: UIViewRepresentable {
    let identifier: String
    let onPaste: (String) -> Void

    final class PasteTarget: UIView {
        let control: UIPasteControl
        var onPaste: ((String) -> Void)?

        override init(frame: CGRect) {
            let configuration = UIPasteControl.Configuration()
            configuration.displayMode = .iconAndLabel
            configuration.cornerStyle = .fixed
            configuration.cornerRadius = JIKAStyle.buttonRadius
            configuration.baseForegroundColor = UIColor(JIKAStyle.primaryButtonInk)
            configuration.baseBackgroundColor = UIColor(JIKAStyle.primaryButtonFill)
            control = UIPasteControl(configuration: configuration)
            super.init(frame: frame)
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
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String else { return }
                Task { @MainActor in
                    guard let self, self.window != nil, self.isUserInteractionEnabled else { return }
                    self.onPaste?(text)
                }
            }
        }
    }

    func makeUIView(context: Context) -> PasteTarget { PasteTarget(frame: .zero) }

    func updateUIView(_ view: PasteTarget, context: Context) {
        let light = context.environment.colorScheme == .light
        view.overrideUserInterfaceStyle = light ? .light : .dark
        view.control.layer.borderWidth = light ? 1 : 0
        view.onPaste = onPaste
        view.control.accessibilityIdentifier = identifier
        view.isUserInteractionEnabled = context.environment.isEnabled
        view.control.target = context.environment.isEnabled ? view : nil
    }
}
#endif
