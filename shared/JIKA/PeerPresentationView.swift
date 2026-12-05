import SwiftUI
#if os(iOS)
import QuickLook
#else
import Quartz
#endif

struct PeerPresentationPreferences: View {
    @AppStorage private var browser: PeerPresentationPolicy
    @AppStorage private var file: PeerPresentationPolicy

    init(registration: UUID, defaults: UserDefaults) {
        _browser = AppStorage(wrappedValue: .ask,
                              PeerPresentationPolicy.key(for: registration, browser: true), store: defaults)
        _file = AppStorage(wrappedValue: .ask,
                           PeerPresentationPolicy.key(for: registration, browser: false), store: defaults)
    }

    var body: some View {
        #if os(iOS)
        preferenceRow("browser.title", icon: "globe", selection: $browser)
        preferenceRow("mcp.viewer.files", icon: "doc", selection: $file)
        #else
        DisclosureGroup("mcp.viewer.incoming") {
            picker("browser.title", selection: $browser)
            picker("mcp.viewer.files", selection: $file)
        }
        #endif
    }

    private func picker(_ title: LocalizedStringKey, selection: Binding<PeerPresentationPolicy>) -> some View {
        Picker(title, selection: selection) {
            ForEach(PeerPresentationPolicy.allCases, id: \.self) { policy in
                Text(policy.title).tag(policy)
            }
        }
    }

    #if os(iOS)
    private func preferenceRow(_ title: LocalizedStringKey, icon: String, selection: Binding<PeerPresentationPolicy>) -> some View {
        Menu {
            picker(title, selection: selection).pickerStyle(.inline)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.body.weight(.medium))
                    .foregroundStyle(JIKAStyle.accentText)
                    .frame(width: 36, height: 36)
                    .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(JIKAStyle.ink)
                    Text(selection.wrappedValue.title).font(.subheadline).foregroundStyle(JIKAStyle.muted)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JIKAStyle.muted)
            }
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(selection.wrappedValue.title))
    }
    #endif
}

private extension PeerPresentationPolicy {
    var title: LocalizedStringKey {
        switch self {
        case .ask: "mcp.viewer.ask"
        case .allow: "mcp.viewer.allow"
        case .deny: "mcp.viewer.deny"
        }
    }
}

@MainActor
struct PeerPresentationView<BrowserContent: View>: View {
    let request: PeerPresentationRequest
    let close: () -> Void
    private let browserContent: (URL) -> BrowserContent
    @ObservedObject private var model: SessionModel
    @ObservedObject private var files: FileTransferSession
    @ObservedObject private var browser: BrowserTunnelSession
    @State private var accepted = false
    @State private var copy: URL?
    @State private var failure: String?
    @State private var reported = false

    init(request: PeerPresentationRequest, close: @escaping () -> Void,
         @ViewBuilder browserContent: @escaping (URL) -> BrowserContent) {
        self.request = request
        self.close = close
        self.browserContent = browserContent
        _accepted = State(initialValue: request.policy == .allow)
        model = request.model
        files = request.model.files
        browser = request.model.browser
    }

    init(request: PeerPresentationRequest, close: @escaping () -> Void) where BrowserContent == RemoteBrowserView {
        self.init(request: request, close: close) { url in
            RemoteBrowserView(session: request.model.browser, initialURL: url, onBack: close)
        }
    }

    private var title: String {
        switch request.content {
        case .browser(let url): return url
        case let .preview(_, path): return path.joined(separator: "/")
        }
    }

    var body: some View {
        VStack {
            if !accepted {
                Text("mcp.presentationrequest").font(.headline)
                Text(model.peerDisplayName ?? String(model.peerFingerprint?.suffix(8) ?? ""))
                Text(title).lineLimit(4).textSelection(.enabled)
                HStack {
                    Button("action.cancel") { report(.declined); close() }
                    Button("mcp.open") { if request.current { accepted = true } }
                }
            } else if let failure {
                Text(failure)
                Button("action.close", action: close)
            } else if let url = request.content.webURL {
                browserContent(url)
                    .onAppear { report(.opened) }
            } else if let copy {
                HStack { Spacer(); Button("action.close", action: close).padding(.horizontal) }
                PresentationPreview(url: copy).onAppear { report(.opened) }
            } else {
                ProgressView("mcp.receiving")
                Button("action.cancel", action: close)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: request.current, initial: true) { _, valid in if !valid { close() } }
        .task(id: accepted) {
            guard accepted, case let .preview(folder, path) = request.content, let name = path.last else { return }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let url = directory.appendingPathComponent(name)
                try await files.download(path, to: url, maximumSize: 64 * 1024 * 1024, folder: folder)
                try Task.checkCancellation()
                guard request.current else { throw CancellationError() }
                #if os(iOS)
                guard QLPreviewController.canPreview(url as NSURL) else { throw FileTransferError.invalidResponse }
                #endif
                copy = url
            } catch {
                try? FileManager.default.removeItem(at: directory)
                failure = error.localizedDescription
                report(.unavailable)
            }
        }
        .onDisappear {
            if let copy { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
            report(.declined)
        }
    }

    private func report(_ state: PeerPresentationState) {
        guard !reported else { return }
        reported = true
        request.report(state)
    }
}

#if os(iOS)
private struct PresentationPreview: UIViewControllerRepresentable {
    let url: URL
    final class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
    func makeCoordinator() -> Source { Source(url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}

// UIKit detaches the underlying view while a terminal or other full-screen cover is presented.
struct PresentationWindowReader: UIViewRepresentable {
    let presenter: PhonePeerPresenter
    var terminal: SessionModel?

    final class Reader: UIView {
        weak var presenter: PhonePeerPresenter?
        weak var terminal: SessionModel?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window {
                presenter?.owningWindow = window
                if terminal != nil { presenter?.terminalAnchor = self }
            }
        }
    }

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.isUserInteractionEnabled = false
        view.presenter = presenter
        view.terminal = terminal
        return view
    }
    func updateUIView(_ view: Reader, context: Context) { view.terminal = terminal }
}

@MainActor
final class PhonePeerPresenter: ObservableObject {
    weak var owningWindow: UIWindow?
    fileprivate weak var terminalAnchor: PresentationWindowReader.Reader?
    @Published private(set) var terminalRequest: PeerPresentationRequest?
    private weak var showing: UIViewController?
    private var requestID: UUID?

    func present(_ request: PeerPresentationRequest) {
        guard !request.claimed, terminalRequest == nil, showing?.presentingViewController == nil, request.current,
              let window = owningWindow ?? request.model.transport.webView.window,
              window.windowScene?.activationState == .foregroundActive,
              var parent = window.rootViewController else { return }
        owningWindow = window
        while let presented = parent.presentedViewController { parent = presented }
        guard !parent.isBeingDismissed, !(parent is UIAlertController) else { return }
        request.claimed = true
        requestID = request.id
        if let anchor = terminalAnchor, anchor.terminal === request.model,
           anchor.window === window, anchor.isDescendant(of: parent.view) {
            terminalRequest = request
            return
        }
        let controller = UIHostingController(rootView: PeerPresentationView(request: request) { [weak self, id = request.id] in
            if self?.requestID == id { self?.dismiss() }
        })
        controller.modalPresentationStyle = .fullScreen
        showing = controller
        parent.present(controller, animated: true)
    }

    func dismiss() {
        requestID = nil
        terminalRequest = nil
        if let controller = showing, let parent = controller.presentingViewController {
            // The browser menu may still be dismissing its popover when Back is tapped.
            // Dismiss from the owner of the browser so the whole presented stack closes.
            let close = { [weak self, weak parent, weak controller] in
                guard let self, let controller, self.showing === controller,
                      let parent, parent.presentedViewController === controller else { return }
                parent.dismiss(animated: false) { [weak self, weak controller] in
                    if self?.showing === controller { self?.showing = nil }
                }
            }
            if let transition = controller.presentedViewController?.transitionCoordinator ?? controller.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { _ in close() }) { return }
            close()
        }
    }

    func closeTerminalRequest(_ request: PeerPresentationRequest) {
        if terminalRequest === request { dismiss() }
    }
}
#else
private struct PresentationPreview: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {}
}

@MainActor
final class MacPeerPresenter: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    func present(_ request: PeerPresentationRequest) {
        guard window == nil, request.current else { return }
        request.claimed = true
        let window = NSWindow(contentViewController: NSHostingController(rootView:
            PeerPresentationView(request: request) { [weak self] in self?.window?.close() }))
        window.title = request.model.peerDisplayName ?? JIKABrand.name
        window.styleMask.insert(.resizable)
        window.setContentSize(NSSize(width: 720, height: 520))
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { window = nil }
}
#endif
