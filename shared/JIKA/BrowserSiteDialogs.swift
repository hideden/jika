import SwiftUI
import WebKit

@MainActor
final class BrowserSiteDialogs: NSObject, ObservableObject, WKUIDelegate {
    struct Request: Identifiable {
        enum Kind { case alert, confirm, prompt }

        let id = UUID()
        let kind: Kind
        let origin: String?
        let message: String
    }

    @Published private(set) var request: Request?
    @Published var input = ""
    private var available = false
    private var reply: ((String?) -> Void)?

    func setAvailable(_ available: Bool) {
        self.available = available
        if !available, let request { finish(request.id, response: nil) }
        #if os(macOS)
        if !available, let panel = openPanel {
            finishOpenPanel(panel, urls: nil)
            panel.cancel(nil)
        }
        #endif
    }

    func present(_ kind: Request.Kind, origin: String?, message: String, defaultText: String? = nil,
                 reply: @escaping (String?) -> Void) {
        guard available, request == nil else { return reply(nil) }
        self.reply = reply
        input = defaultText ?? ""
        request = Request(kind: kind, origin: origin, message: message)
    }

    func finish(_ id: UUID, response: String?) {
        guard request?.id == id else { return }
        let completion = reply
        reply = nil
        request = nil
        input = ""
        completion?(response)
    }

    // Attribute iframe dialogs to the initiating security origin. A document URL or
    // site-supplied title can identify a different site (e.g. an inherited origin).
    private func origin(of frame: WKFrameInfo) -> String? {
        let origin = frame.securityOrigin
        return Self.origin(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    static func origin(scheme: String, host: String, port: Int) -> String? {
        guard ["http", "https"].contains(scheme), !host.isEmpty else { return nil }
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = scheme == "https" ? 443 : 80
        let suffix = port > 0 && port != defaultPort ? ":\(port)" : ""
        return "\(scheme)://\(address)\(suffix)"
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        present(.alert, origin: origin(of: frame), message: message) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        present(.confirm, origin: origin(of: frame), message: message) { completionHandler($0 != nil) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        present(.prompt, origin: origin(of: frame), message: prompt, defaultText: defaultText, reply: completionHandler)
    }

    #if os(macOS)
    private var openPanel: NSOpenPanel?
    private var openPanelReply: (@MainActor ([URL]?) -> Void)?

    // Without this method WebKit on macOS treats every file input as cancelled.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        chooseFiles(in: webView.window, multiple: parameters.allowsMultipleSelection,
                    directories: parameters.allowsDirectories, reply: completionHandler)
    }

    func chooseFiles(in window: NSWindow?, multiple: Bool, directories: Bool,
                     reply: @escaping @MainActor ([URL]?) -> Void) {
        guard available, openPanel == nil, let window else { return reply(nil) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = multiple
        openPanel = panel
        openPanelReply = reply
        panel.beginSheetModal(for: window) { response in
            self.finishOpenPanel(panel, urls: response == .OK ? panel.urls : nil)
        }
    }

    // WebKit requires exactly one reply, whether the sheet or a tab change ends the panel first.
    private func finishOpenPanel(_ panel: NSOpenPanel, urls: [URL]?) {
        guard openPanel === panel else { return }
        let reply = openPanelReply
        openPanel = nil
        openPanelReply = nil
        reply?(urls)
    }
    #endif
}

@MainActor
struct BrowserSiteDialogPresenter: ViewModifier {
    @ObservedObject var dialogs: BrowserSiteDialogs
    let isAvailable: Bool

    func body(content: Content) -> some View {
        let request = dialogs.request
        let title = request?.origin.map { Text(verbatim: $0) } ?? Text("browser.dialog.website")
        let presented = Binding(get: { request != nil }, set: { visible in
            guard !visible, let request else { return }
            // A button can dismiss the native alert before its action runs.
            Task { @MainActor in dialogs.finish(request.id, response: nil) }
        })
        content
            .alert(title, isPresented: presented, presenting: request) { request in
                if request.kind == .prompt {
                    TextField("browser.dialog.input", text: $dialogs.input)
                }
                if request.kind != .alert {
                    Button("action.cancel", role: .cancel) { dialogs.finish(request.id, response: nil) }
                }
                Button("browser.dialog.ok") { dialogs.finish(request.id, response: dialogs.input) }
                    .keyboardShortcut(.defaultAction)
            } message: { request in
                Text(verbatim: request.message)
            }
            .onAppear { dialogs.setAvailable(isAvailable) }
            .onChange(of: isAvailable) { _, available in dialogs.setAvailable(available) }
            .onDisappear { dialogs.setAvailable(false) }
    }
}
