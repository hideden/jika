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
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("mcp.viewer.incoming")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JIKAStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("mcp.viewer.open.hint")
                    .font(.callout)
                    .foregroundStyle(JIKAStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            preferenceRow("browser.title", icon: "globe", selection: $browser)
            preferenceRow("mcp.viewer.files", icon: "doc", selection: $file)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
    #else
    private func preferenceRow(_ title: LocalizedStringKey, icon: String, selection: Binding<PeerPresentationPolicy>) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(JIKAStyle.accentText)
                .frame(width: 26, height: 26)
                .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 13)).foregroundStyle(JIKAStyle.ink)
            Spacer(minLength: 12)
            picker(title, selection: selection)
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
        }
        .frame(minHeight: 30)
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
    @ObservedObject var request: PeerPresentationRequest
    let close: () -> Void
    private let browserContent: (URL) -> BrowserContent
    @ObservedObject private var model: SessionModel
    @ObservedObject private var files: FileTransferSession
    @ObservedObject private var browser: BrowserTunnelSession
    @State private var accepted = false
    @State private var copy: PresentationFileCopy?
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
        case .offeredFile(let name, _): return name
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
                PresentationPreview(url: copy.url).onAppear { report(.opened) }
            } else {
                ProgressView("mcp.receiving")
                Button("action.cancel", action: close)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: request.current, initial: true) { _, valid in if !valid { close() } }
        .task(id: accepted) {
            guard accepted, request.content.webURL == nil else { return }
            do {
                let preview = try await request.temporaryPreview()
                #if os(iOS)
                guard QLPreviewController.canPreview(preview.url as NSURL) else { throw FileTransferError.invalidResponse }
                #endif
                copy = preview
            } catch {
                failure = error.localizedDescription
                report(.unavailable)
            }
        }
        .onDisappear {
            copy = nil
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
    @Published private(set) var terminalNavigationID: UUID?
    private weak var showing: UIViewController?
    private var requestID: UUID?

    /// Switch inside the current terminal when it is already frontmost. A
    /// browser, screen or settings sheet above it needs to be dismissed first.
    func handleTerminalAlert(_ tab: UUID, in model: SessionModel) -> Bool {
        guard let window = owningWindow, let anchor = terminalAnchor, anchor.window === window,
              anchor.terminal === model, var front = window.rootViewController else { return false }
        while let child = front.presentedViewController { front = child }
        guard !front.isBeingDismissed, anchor.isDescendant(of: front.view) else { return false }
        if model.alertTabState(tab) == .missing {
            // A stale notification should not interrupt the current shell.
            let alert = UIAlertController(title: L("terminal.alerts.closed"), message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("action.close"), style: .cancel))
            front.present(alert, animated: true)
            return true
        }
        guard model.openAlertTab(tab) else { return false }
        dismiss()
        // Reset any split, open menu or browser pane without replacing the
        // containing full-screen presentation or its live transport.
        terminalNavigationID = UUID()
        return true
    }

    func dismissForTerminalAlert(keeping model: SessionModel?, completion: @escaping @MainActor () -> Void) {
        terminalRequest = nil
        requestID = nil
        showing = nil
        guard let root = owningWindow?.rootViewController, var top = root.presentedViewController else {
            completion()
            return
        }
        // When a sheet covers the requested terminal, dismiss just that
        // sheet. Dismissing the underlying SwiftUI cover as well can make
        // its old navigation state race a new full-screen presentation.
        var parent = root
        while let next = top.presentedViewController {
            if let model, let anchor = terminalAnchor, anchor.terminal === model,
               anchor.isDescendant(of: top.view) { parent = top }
            top = next
        }
        let close = {
            guard parent.presentedViewController != nil else { return completion() }
            parent.dismiss(animated: false, completion: completion)
        }
        if let transition = top.transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { _ in
               DispatchQueue.main.async { close() }
           }) { return }
        close()
    }

    /// One request at a time fills the screen. A newer request replaces the one shown.
    func present(_ request: PeerPresentationRequest) {
        guard !request.claimed, request.current,
              let window = owningWindow ?? request.model.transport.webView.window,
              window.windowScene?.activationState == .foregroundActive else { return }
        owningWindow = window
        if let shown = showing as? UIHostingController<AnyView>, shown.presentingViewController != nil, !shown.isBeingDismissed {
            request.claimed = true
            requestID = request.id
            shown.rootView = view(for: request)
            return
        }
        guard var parent = window.rootViewController else { return }
        while let presented = parent.presentedViewController { parent = presented }
        guard !parent.isBeingDismissed, !(parent is UIAlertController) else { return }
        request.claimed = true
        requestID = request.id
        if let anchor = terminalAnchor, anchor.terminal === request.model,
           anchor.window === window, anchor.isDescendant(of: parent.view) {
            terminalRequest = request
            return
        }
        terminalRequest = nil
        let controller = UIHostingController(rootView: view(for: request))
        controller.modalPresentationStyle = .fullScreen
        showing = controller
        parent.present(controller, animated: true)
    }

    // The identity resets the view's state when a newer request takes the same screen.
    private func view(for request: PeerPresentationRequest) -> AnyView {
        AnyView(PeerPresentationView(request: request) { [weak self, id = request.id] in
            if self?.requestID == id { self?.dismiss() }
        }.id(request.id))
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

/// Each request opens its own window, so an agent can show several files side by side.
@MainActor
final class MacPeerPresenter: NSObject, NSWindowDelegate {
    /// Requests can arrive in bursts. Past this many windows, the oldest closes to make room.
    static let maximumWindows = 10
    /// Oldest first.
    private(set) var windows: [NSWindow] = []

    func present(_ request: PeerPresentationRequest) {
        guard request.current else { return }
        request.claimed = true
        while windows.count >= Self.maximumWindows { windows.removeFirst().close() }
        weak var shown: NSWindow?
        let window = NSWindow(contentViewController: NSHostingController(rootView:
            PeerPresentationView(request: request) { shown?.close() }))
        shown = window
        window.title = request.model.peerDisplayName ?? JIKABrand.name
        window.styleMask.insert(.resizable)
        window.setContentSize(NSSize(width: 720, height: 520))
        window.isReleasedWhenClosed = false
        window.delegate = self
        if let previous = windows.last(where: \.isVisible) {
            // Offset from the newest window so each title bar stays reachable.
            window.setFrameTopLeftPoint(NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24))
            if let screen = previous.screen ?? NSScreen.main {
                window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false)
            }
        } else {
            window.center()
        }
        windows.append(window)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        // AppKit may retain the closed window. Release its preview and temporary file now.
        window.contentViewController = nil
        windows.removeAll { $0 === window }
    }
}
#endif
