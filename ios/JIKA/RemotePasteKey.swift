import SwiftUI
import UIKit

@MainActor
func loadRemotePasteText(from providers: [NSItemProvider], receive: @escaping @MainActor (String) -> Void) {
    guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
    provider.loadObject(ofClass: NSString.self) { value, _ in
        guard let text = value as? String, !text.isEmpty else { return }
        Task { @MainActor in receive(text) }
    }
}

struct RemotePasteKey: View {
    let width: CGFloat
    var height: CGFloat = 44
    let id: String
    @ObservedObject var history: RemotePasteHistory
    let send: (String) -> Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsHistory = false

    init(width: CGFloat, height: CGFloat = 44, id: String, history: RemotePasteHistory? = nil,
         send: @escaping (String) -> Bool) {
        self.width = width
        self.height = height
        self.id = id
        self.history = history ?? .shared
        self.send = send
    }

    var body: some View {
        PasteKeyControl(id: id, paste: { text in
            guard isEnabled, !showsHistory else { return }
            history.send(text, recording: true, using: send)
        }, openHistory: {
            if isEnabled { showsHistory = true }
        })
        .id(colorScheme)
        .frame(width: width, height: height)
        .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
            ViewerMenuPanel(layout: .pasteHistory, closeID: "paste.history.close",
                            close: { showsHistory = false }) {
                RemotePasteHistoryList(history: history) { text in
                    showsHistory = false
                    if isEnabled { history.send(text, recording: false, using: send) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("paste.history")
        }
        .onChange(of: isEnabled) { _, enabled in if !enabled { showsHistory = false } }
        .onDisappear { showsHistory = false }
    }
}

struct RemotePasteHistoryList: View {
    @ObservedObject var history: RemotePasteHistory = .shared
    let select: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if history.entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .accessibilityHidden(true)
                    Text("paste.history.empty")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(JIKAStyle.muted)
                .frame(maxWidth: .infinity)
                .padding(16)
            } else {
                ForEach(history.entries) { entry in
                    if entry.id != history.entries.first?.id {
                        Divider().padding(.horizontal, 12)
                    }
                    Button { select(entry.text) } label: {
                        HStack(spacing: 12) {
                            Text(verbatim: entry.preview)
                                .font(.callout.monospaced())
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "doc.on.clipboard")
                                .font(.footnote)
                                .foregroundStyle(JIKAStyle.muted)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("paste.history." + entry.id.uuidString)
                }
            }
        }
    }
}

private struct PasteKeyControl: UIViewRepresentable {
    let id: String
    let paste: (String) -> Void
    let openHistory: () -> Void

    final class Target: UIView {
        let control: UIPasteControl
        private let historyIcon = UIImageView(image: UIImage(systemName: "clock.arrow.circlepath"))
        var pasteText: ((String) -> Void)?
        var openHistory: (() -> Void)?
        private lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))

        init(colorScheme: ColorScheme) {
            // The system renders its paste glyph out of process, where dynamic
            // colors can otherwise resolve against the device's appearance.
            let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
            let fill = UIColor(JIKAStyle.keyboardControlFill).resolvedColor(with: traits)
            let ink = UIColor(JIKAStyle.keyboardControlInk).resolvedColor(with: traits)
            let config = UIPasteControl.Configuration()
            config.displayMode = .iconOnly
            config.cornerStyle = .fixed
            config.cornerRadius = 10
            config.baseBackgroundColor = fill
            config.baseForegroundColor = ink
            control = UIPasteControl(configuration: config)
            super.init(frame: .zero)
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
            // History remains available even while UIKit dims an empty pasteboard.
            backgroundColor = fill
            layer.cornerRadius = 10
            layer.cornerCurve = .continuous
            addSubview(control)
            historyIcon.tintColor = ink
            historyIcon.contentMode = .scaleAspectFit
            historyIcon.isAccessibilityElement = false
            historyIcon.isUserInteractionEnabled = false
            addSubview(historyIcon)
            // Receive holds on the containing key even when the system disables
            // the paste control because the clipboard has no text.
            hold.minimumPressDuration = 0.45
            addGestureRecognizer(hold)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            // On compact rows UIKit drops the glyph when asked to lay the paste
            // control out below its icon width. Fit a full-size control to the key.
            if bounds.width > 0, bounds.height > 0 {
                let layoutWidth = max(44, bounds.width)
                let scale = bounds.width / layoutWidth
                control.bounds = CGRect(x: 0, y: 0, width: layoutWidth, height: bounds.height / scale)
                control.center = CGPoint(x: bounds.midX, y: bounds.midY)
                control.transform = CGAffineTransform(scaleX: scale, y: scale)
            } else {
                control.bounds = .zero
            }
            let side = min(11, bounds.width * 0.28, bounds.height * 0.24)
            historyIcon.frame = CGRect(x: 3, y: bounds.maxY - side - 3, width: side, height: side)
        }

        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { openHistory?() }
        }

        func update(enabled: Bool) {
            isUserInteractionEnabled = enabled
            if enabled != (control.target != nil) { control.target = enabled ? self : nil }
            hold.isEnabled = enabled
            control.accessibilityHint = L("paste.history.hold")
            control.accessibilityCustomActions = enabled ? [
                UIAccessibilityCustomAction(name: L("paste.history.title")) { [weak self] _ in
                    self?.openHistory?()
                    return true
                }
            ] : nil
        }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let pasteText, isUserInteractionEnabled, window != nil else { return }
            // Keep the callback for the terminal tab or screen-control grant
            // that the user actually tapped while the provider loads its text.
            loadRemotePasteText(from: itemProviders) { [weak self] text in
                guard let self, self.window != nil, self.isUserInteractionEnabled else { return }
                pasteText(text)
            }
        }
    }

    func makeUIView(context: Context) -> Target { Target(colorScheme: context.environment.colorScheme) }

    func updateUIView(_ target: Target, context: Context) {
        target.control.accessibilityIdentifier = id
        target.openHistory = openHistory
        target.pasteText = paste
        target.update(enabled: context.environment.isEnabled)
    }
}
