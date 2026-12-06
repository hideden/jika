import SwiftUI

/// The system paste control authorizes only an explicit paste from the user.
struct ExchangePasteButton: View {
    let identifier: String
    let onPaste: (String) -> Void

    var body: some View {
        #if os(iOS)
        PhonePasteButton(identifier: identifier, onPaste: onPaste)
            .frame(maxWidth: .infinity)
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
private struct PhonePasteButton: UIViewRepresentable {
    let identifier: String
    let onPaste: (String) -> Void

    final class PasteTarget: UIView {
        private let labeledControl = control(displayMode: .iconAndLabel)
        private lazy var compactControl: UIPasteControl = {
            let control = Self.control(displayMode: .iconOnly)
            addSubview(control)
            return control
        }()
        private var showsCompactControl = false
        var onPaste: ((String) -> Void)?
        var identifier = ""
        var showsBorder = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
            labeledControl.translatesAutoresizingMaskIntoConstraints = false
            labeledControl.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(labeledControl)
            NSLayoutConstraint.activate([
                labeledControl.leadingAnchor.constraint(equalTo: leadingAnchor),
                labeledControl.topAnchor.constraint(equalTo: topAnchor),
                labeledControl.heightAnchor.constraint(equalTo: heightAnchor),
                labeledControl.widthAnchor.constraint(greaterThanOrEqualTo: widthAnchor)
            ])
        }

        required init?(coder: NSCoder) { nil }

        private static func control(displayMode: UIPasteControl.DisplayMode) -> UIPasteControl {
            let configuration = UIPasteControl.Configuration()
            configuration.displayMode = displayMode
            configuration.cornerStyle = .fixed
            configuration.cornerRadius = JIKAStyle.buttonRadius
            configuration.baseForegroundColor = UIColor(JIKAStyle.primaryButtonInk)
            configuration.baseBackgroundColor = UIColor(JIKAStyle.primaryButtonFill)
            let control = UIPasteControl(configuration: configuration)
            control.layer.cornerRadius = JIKAStyle.buttonRadius
            control.layer.cornerCurve = .continuous
            control.layer.borderColor = UIColor(JIKAStyle.accentLine)
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).cgColor
            return control
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0 else { return }
            // UIKit omits the entire protected button face if its content cannot fit.
            let compact = labeledControl.bounds.width > bounds.width
            if compact != showsCompactControl {
                labeledControl.isHidden = compact
                compactControl.isHidden = !compact
                showsCompactControl = compact
            }
            let visible = compact ? compactControl : labeledControl
            if compact { visible.frame = bounds }
            visible.accessibilityIdentifier = identifier
            visible.layer.borderWidth = showsBorder ? 1 : 0
            visible.target = isUserInteractionEnabled ? self : nil
        }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let onPaste else { return }
            receiveRemotePaste(itemProviders, onPasteImage: nil, onPasteText: onPaste)
        }
    }

    func makeUIView(context: Context) -> PasteTarget { PasteTarget(frame: .zero) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteTarget, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(context.environment.dynamicTypeSize))
        let lineHeight = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).lineHeight
        return CGSize(width: width, height: max(52, ceil(lineHeight) + 20))
    }

    func updateUIView(_ view: PasteTarget, context: Context) {
        let light = context.environment.colorScheme == .light
        view.overrideUserInterfaceStyle = light ? .light : .dark
        view.showsBorder = light
        view.onPaste = onPaste
        view.identifier = identifier
        view.isUserInteractionEnabled = context.environment.isEnabled
        view.setNeedsLayout()
    }
}
#endif
