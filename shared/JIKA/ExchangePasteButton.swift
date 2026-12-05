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
struct ViewerMenuPasteButton: View {
    let identifier: String
    var onPasteImage: RemotePasteImageHandler? = nil
    let onPaste: (String) -> Void

    var body: some View {
        PhonePasteButton(identifier: identifier, menuStyle: true, onPasteImage: onPasteImage, onPaste: onPaste)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
    }
}

private struct PhonePasteButton: UIViewRepresentable {
    let identifier: String
    var menuStyle = false
    var onPasteImage: RemotePasteImageHandler? = nil
    let onPaste: (String) -> Void

    final class PasteTarget: UIView {
        private let labeledControl: UIPasteControl
        private lazy var compactControl: UIPasteControl = {
            let control = Self.control(menuStyle: menuStyle, displayMode: .iconOnly)
            addSubview(control)
            return control
        }()
        private let menuStyle: Bool
        private var showsCompactControl = false
        var onPaste: ((String) -> Void)?
        var onPasteImage: RemotePasteImageHandler?
        var identifier = ""
        var showsBorder = false

        init(menuStyle: Bool) {
            self.menuStyle = menuStyle
            labeledControl = Self.control(menuStyle: menuStyle, displayMode: .iconAndLabel)
            super.init(frame: .zero)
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

        private static func control(menuStyle: Bool, displayMode: UIPasteControl.DisplayMode) -> UIPasteControl {
            let configuration = UIPasteControl.Configuration()
            configuration.displayMode = displayMode
            configuration.cornerStyle = .fixed
            configuration.cornerRadius = JIKAStyle.buttonRadius
            configuration.baseForegroundColor = menuStyle ? .label : UIColor(JIKAStyle.primaryButtonInk)
            configuration.baseBackgroundColor = menuStyle ? .secondarySystemFill : UIColor(JIKAStyle.primaryButtonFill)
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
            receiveRemotePaste(itemProviders, onPasteImage: onPasteImage, onPasteText: onPaste)
        }
    }

    func makeUIView(context: Context) -> PasteTarget { PasteTarget(menuStyle: menuStyle) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteTarget, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(context.environment.dynamicTypeSize))
        let lineHeight = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).lineHeight
        let minimumHeight: CGFloat = menuStyle ? 44 : 52
        return CGSize(width: width, height: max(minimumHeight, ceil(lineHeight) + 20))
    }

    func updateUIView(_ view: PasteTarget, context: Context) {
        let light = context.environment.colorScheme == .light
        view.overrideUserInterfaceStyle = light ? .light : .dark
        view.showsBorder = light && !menuStyle
        view.onPaste = onPaste
        view.onPasteImage = onPasteImage
        view.acceptsRemotePasteImages(onPasteImage != nil)
        view.identifier = identifier
        view.isUserInteractionEnabled = context.environment.isEnabled
        view.setNeedsLayout()
    }
}
#endif
