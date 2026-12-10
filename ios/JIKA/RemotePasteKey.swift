import SwiftUI
import UIKit
import UniformTypeIdentifiers

typealias RemotePasteImageHandler = @MainActor (Result<Data, Error>) -> Void

private extension UIPasteConfiguration {
    convenience init(acceptsRemoteImages: Bool) {
        self.init(forAccepting: NSString.self)
        if acceptsRemoteImages { addAcceptableTypeIdentifiers([UTType.image.identifier]) }
    }
}

extension UIPasteboard {
    func hasRemotePasteContent(acceptsImages: Bool) -> Bool {
        if hasStrings || (acceptsImages && hasImages) { return true }
        let configuration = UIPasteConfiguration(acceptsRemoteImages: acceptsImages)
        return contains(pasteboardTypes: configuration.acceptableTypeIdentifiers)
    }
}

extension UIView {
    func acceptsRemotePasteImages(_ enabled: Bool) {
        if let configuration = pasteConfiguration,
           configuration.acceptableTypeIdentifiers.contains(UTType.image.identifier) == enabled { return }
        pasteConfiguration = UIPasteConfiguration(acceptsRemoteImages: enabled)
    }

    /// Preserve the destination from the original tap while UIKit loads the clipboard.
    func receiveRemotePaste(_ providers: [NSItemProvider], onPasteImage: RemotePasteImageHandler?,
                            onPasteText: @escaping @MainActor (String) -> Void) {
        guard window != nil, isUserInteractionEnabled else { return }
        let imageHandler: RemotePasteImageHandler? = onPasteImage.map { handle in
            { [weak self] result in
                guard let self, self.window != nil, self.isUserInteractionEnabled,
                      self.pasteConfiguration?.acceptableTypeIdentifiers.contains(UTType.image.identifier) == true else { return }
                handle(result)
            }
        }
        loadRemotePaste(from: providers, onPasteImage: imageHandler) { [weak self] text in
            guard let self, self.window != nil, self.isUserInteractionEnabled else { return }
            onPasteText(text)
        }
    }
}

@MainActor
func loadRemotePaste(from providers: [NSItemProvider], onPasteImage: RemotePasteImageHandler?,
                     onPasteText: @escaping @MainActor (String) -> Void) {
    if let onPasteImage {
        for provider in providers {
            let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.filter { $0.conforms(to: .image) }
            guard let type = types.first(where: { $0 == .png }) ?? types.first else { continue }
            loadRemotePasteImage(provider, type: type, receive: onPasteImage)
            return
        }
    }
    loadRemotePasteText(from: providers, receive: onPasteText)
}

private func loadRemotePasteImage(_ provider: NSItemProvider, type: UTType, receive: @escaping RemotePasteImageHandler) {
    // Clipboard providers may vend data or a UIImage without a file representation.
    provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
        Task.detached(priority: .userInitiated) {
            if let data {
                do { await receive(.success(try TerminalClipboardImage.png(from: data))); return }
                catch TerminalClipboardImage.ReadError.unreadable { /* Try UIKit's object representation. */ }
                catch { await receive(.failure(error)); return }
            }
            provider.loadObject(ofClass: UIImage.self) { value, _ in
                let result = Result {
                    guard let image = value as? UIImage else { throw TerminalClipboardImage.ReadError.unreadable }
                    let pixels = image.size.width * image.scale * image.size.height * image.scale
                    guard pixels <= CGFloat(TerminalClipboardImage.maximumPixels) else {
                        throw TerminalClipboardImage.ReadError.dimensionsTooLarge
                    }
                    guard let data = image.pngData() else { throw TerminalClipboardImage.ReadError.unreadable }
                    return try TerminalClipboardImage.png(from: data)
                }
                Task { @MainActor in receive(result) }
            }
        }
    }
}

@MainActor
func loadRemotePasteText(from providers: [NSItemProvider], receive: @escaping @MainActor (String) -> Void) {
    guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
    provider.loadObject(ofClass: NSString.self) { value, _ in
        guard let text = value as? String else { return }
        Task { @MainActor in receive(text) }
    }
}

struct RemotePasteKey: View {
    let width: CGFloat
    var height: CGFloat = 44
    let id: String
    let webDrawsKeyFace: Bool
    @ObservedObject var history: RemotePasteHistory
    let onPasteImage: RemotePasteImageHandler?
    let send: (String) -> Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsHistory = false

    init(width: CGFloat, height: CGFloat = 44, id: String, webDrawsKeyFace: Bool = false,
         history: RemotePasteHistory? = nil, onPasteImage: RemotePasteImageHandler? = nil,
         send: @escaping (String) -> Bool) {
        self.width = width
        self.height = height
        self.id = id
        self.webDrawsKeyFace = webDrawsKeyFace
        self.history = history ?? .shared
        self.onPasteImage = onPasteImage
        self.send = send
    }

    var body: some View {
        PasteKeyControl(id: id, onPasteImage: onPasteImage.map { handle in
            { result in
                guard isEnabled, !showsHistory else { return }
                handle(result)
            }
        }, paste: { text in
            guard isEnabled, !showsHistory else { return }
            history.send(text, recording: true, using: send)
        }, openHistory: {
            if isEnabled { showsHistory = true }
        })
        .id(colorScheme)
        .background {
            // UIKit draws its paste face above the SVG when available.
            if !webDrawsKeyFace {
                ScreenKeyStyle(isKeyboardControl: true, height: height).surface(
                    ScreenKeyStyle.accessoryIcon(Image(.pasteKeyIcon), width: width), pressed: false
                )
                .accessibilityHidden(true)
            }
        }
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
    @State private var clearError: String?
    @State private var failureTitle: LocalizedStringKey = "paste.history.clear.failed"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if history.entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .accessibilityHidden(true)
                    Text(history.isRecordingEnabled ? "paste.history.empty" : "paste.history.off")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(JIKAStyle.muted)
                .frame(maxWidth: .infinity)
                .padding(16)
            } else {
                Text("paste.history.local")
                    .font(.footnote)
                    .foregroundStyle(JIKAStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                Button(role: .destructive) {
                    do { try history.clear() }
                    catch { report(error, as: "paste.history.clear.failed") }
                } label: {
                    Label("paste.history.clear", systemImage: "trash")
                        .font(.callout)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("paste.history.clear")
                Divider()
                ForEach(history.entries) { entry in
                    if entry.id != history.entries.first?.id {
                        Divider().padding(.horizontal, 12)
                    }
                    // The panel scrolls a plain stack, which has no swipe actions, so each row carries its own delete button.
                    // It takes the place of the clipboard glyph: with both, a full preview no longer fits on one line.
                    HStack(spacing: 0) {
                        Button { select(entry.text) } label: {
                            Text(verbatim: entry.preview)
                                .font(.callout.monospaced())
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                                .frame(minHeight: 44)
                                .padding(.leading, 12)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("paste.history." + entry.id.uuidString)
                        Button {
                            do { try history.remove(entry.id) }
                            catch { report(error, as: "paste.history.delete.failed") }
                        } label: {
                            Image(systemName: "trash")
                                .font(.footnote)
                                .foregroundStyle(JIKAStyle.muted)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("action.delete")
                        .accessibilityValue(Text(verbatim: entry.preview))
                        .accessibilityIdentifier("paste.history.delete." + entry.id.uuidString)
                    }
                }
            }
        }
        .alert(failureTitle, isPresented: Binding(
            get: { clearError != nil }, set: { if !$0 { clearError = nil } }
        )) {
            Button("action.close", role: .cancel) {}
        } message: {
            Text(verbatim: clearError ?? "")
        }
    }

    private func report(_ error: Error, as title: LocalizedStringKey) {
        failureTitle = title
        clearError = error.localizedDescription
    }
}

private struct PasteKeyControl: UIViewRepresentable {
    let id: String
    let onPasteImage: RemotePasteImageHandler?
    let paste: (String) -> Void
    let openHistory: () -> Void

    func makeUIView(context: Context) -> RemotePasteKeyView {
        RemotePasteKeyView(colorScheme: context.environment.colorScheme)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RemotePasteKeyView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ view: RemotePasteKeyView, context: Context) {
        view.control.accessibilityIdentifier = id
        view.pasteText = paste
        view.onPasteImage = onPasteImage
        view.openHistory = openHistory
        view.acceptsRemotePasteImages(onPasteImage != nil)
        view.setEnabled(context.environment.isEnabled)
    }
}

final class RemotePasteKeyView: UIView {
    let control: UIPasteControl
    var pasteText: ((String) -> Void)?
    var onPasteImage: RemotePasteImageHandler?
    var openHistory: (() -> Void)?
    private let historyIcon = UIImageView(image: UIImage(systemName: "clock.arrow.circlepath"))
    private lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))

    init(colorScheme: ColorScheme) {
        let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        let ink = UIColor(JIKAStyle.keyboardControlInk).resolvedColor(with: traits)
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .fixed
        configuration.cornerRadius = 10
        configuration.baseBackgroundColor = UIColor(JIKAStyle.keyboardControlFill).resolvedColor(with: traits)
        configuration.baseForegroundColor = ink
        control = UIPasteControl(configuration: configuration)
        super.init(frame: .zero)
        addSubview(control)
        control.isHidden = true
        control.accessibilityHint = L("paste.history.hold")
        accessibilityLabel = L("paste.history.title")
        accessibilityTraits = .button
        historyIcon.tintColor = ink
        historyIcon.contentMode = .scaleAspectFit
        historyIcon.isAccessibilityElement = false
        addSubview(historyIcon)
        hold.minimumPressDuration = 0.45
        addGestureRecognizer(hold)
        NotificationCenter.default.addObserver(self, selector: #selector(updateClipboardAvailability),
                                               name: UIPasteboard.changedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateClipboardAvailability),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateClipboardAvailability()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        // Keep the protected button large enough for UIKit to draw before fitting it to the key.
        let intrinsic = control.intrinsicContentSize
        let scale = min(1, bounds.width / max(44, intrinsic.width), bounds.height / max(44, intrinsic.height))
        control.bounds = CGRect(x: 0, y: 0, width: bounds.width / scale, height: bounds.height / scale)
        control.center = CGPoint(x: bounds.midX, y: bounds.midY)
        control.transform = CGAffineTransform(scaleX: scale, y: scale)
        let side = min(11, bounds.width * 0.28, bounds.height * 0.24)
        historyIcon.frame = CGRect(x: 3, y: bounds.maxY - side - 3, width: side, height: side)
    }

    func setEnabled(_ enabled: Bool) {
        isUserInteractionEnabled = enabled
        hold.isEnabled = enabled
        if enabled != (control.target != nil) { control.target = enabled ? self : nil }
        control.accessibilityCustomActions = enabled ? [
            UIAccessibilityCustomAction(name: L("paste.history.title")) { [weak self] _ in
                self?.showHistory() == true
            }
        ] : nil
        updateClipboardAvailability()
    }

    @objc private func updateClipboardAvailability() {
        guard window != nil else { return }
        // Only inspect available types. UIKit supplies the content after a tap.
        let canPaste = isUserInteractionEnabled && UIPasteboard.general.hasRemotePasteContent(acceptsImages: onPasteImage != nil)
        control.isHidden = !canPaste
        isAccessibilityElement = isUserInteractionEnabled && !canPaste
    }

    override func accessibilityActivate() -> Bool {
        return isAccessibilityElement && showHistory()
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard let pasteText else { return }
        receiveRemotePaste(itemProviders, onPasteImage: onPasteImage, onPasteText: pasteText)
    }

    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began { showHistory() }
    }

    @discardableResult private func showHistory() -> Bool {
        guard isUserInteractionEnabled, let openHistory else { return false }
        openHistory()
        return true
    }
}
