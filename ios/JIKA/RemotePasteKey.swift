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
        .frame(width: width, height: height)
        .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                Text("paste.history.title").font(.headline)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                ScrollView {
                    RemotePasteHistoryList(history: history) { text in
                        showsHistory = false
                        if isEnabled { history.send(text, recording: false, using: send) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(idealHeight: min(264, CGFloat(max(1, history.entries.count)) * 44))
            }
            .frame(idealWidth: 290, maxWidth: 320)
            .accessibilityIdentifier("paste.history")
            .presentationCompactAdaptation(.popover)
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
                Text("paste.history.empty").font(.callout).foregroundStyle(.secondary).padding(12)
            } else {
                ForEach(history.entries) { entry in
                    Button { select(entry.text) } label: {
                        Text(verbatim: entry.preview)
                            .font(.callout.monospaced()).lineLimit(2)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 12).contentShape(Rectangle())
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

        override init(frame: CGRect) {
            let config = UIPasteControl.Configuration()
            config.displayMode = .iconOnly
            config.cornerStyle = .fixed
            config.cornerRadius = 10
            config.baseBackgroundColor = UIColor(JIKAStyle.keyboardControlFill)
            config.baseForegroundColor = UIColor(JIKAStyle.keyboardControlInk)
            control = UIPasteControl(configuration: config)
            super.init(frame: frame)
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
            addSubview(control)
            historyIcon.tintColor = .secondaryLabel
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
            control.frame = bounds
            let side = min(11, bounds.width * 0.28, bounds.height * 0.24)
            historyIcon.frame = CGRect(x: 3, y: bounds.maxY - side - 3, width: side, height: side)
        }

        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { openHistory?() }
        }

        func update(enabled: Bool) {
            isUserInteractionEnabled = enabled
            control.target = enabled ? self : nil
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

    func makeUIView(context: Context) -> Target { Target(frame: .zero) }

    func updateUIView(_ target: Target, context: Context) {
        target.control.accessibilityIdentifier = id
        target.openHistory = openHistory
        target.pasteText = paste
        target.update(enabled: context.environment.isEnabled)
    }
}
