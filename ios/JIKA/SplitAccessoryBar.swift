import Combine
import SwiftUI
import WebKit

/// Both terminal modes use the same row layout and pointer handling as their single-pane counterparts.
@MainActor
struct SplitAccessoryBar: View {
    @ObservedObject var display: TerminalDisplay
    let browser: RemoteBrowserTabs?
    let terminalWritable: Bool
    let mode: TerminalPhoneKeyboardMode
    let setMode: (TerminalPhoneKeyboardMode) -> Void

    @ObservedObject private var preferences = TerminalAccessoryPreferences.shared
    @AppStorage(TerminalKeyboardPreferences.Scope.terminal.repeatDelayTenthsKey)
    private var repeatDelay = TerminalKeyboardPreferences.defaultRepeatDelayTenths
    @State private var browserTab: UUID?
    @State private var height: CGFloat = 57
    @State private var pasteFrame = CGRect.zero
    @State private var editingCommands = false
    @State private var browserModifiers: Set<GuestInputFrame.Modifier> = []

    private var modifiers: [String: String] {
        guard browser != nil else { return display.accessoryModifiers }
        var states: [String: String] = [:]
        if browserModifiers.contains(.control) { states["ctrl"] = "once" }
        if browserModifiers.contains(.option) { states["alt"] = "once" }
        return states
    }

    var body: some View {
        let target = browser.map { browserTab ?? $0.selectedTab.id } ?? display.revision
        let enabled = browser != nil || terminalWritable
        VStack(spacing: 0) {
            if browser != nil || !display.hasInputDraft {
                SplitAccessory(target: target, mode: mode, browser: browser != nil, enabled: enabled,
                               keys: preferences.layout.visibleIDs,
                               delay: TerminalKeyboardPreferences.repeatDelayMilliseconds(forTenths: repeatDelay),
                               modifiers: modifiers,
                               action: { key in activate(key, target: target) }, layout: { size, paste in
                    if size != height { height = size }
                    if pasteFrame != paste { pasteFrame = paste }
                })
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .overlay(alignment: .topLeading) {
                    if enabled, !pasteFrame.isEmpty {
                        RemotePasteKey(width: pasteFrame.width, height: pasteFrame.height, id: "terminal.accessory.paste", webDrawsKeyFace: true,
                                      onPasteImage: browser == nil ? display.sharedAccessoryImagePaste(target: target) : nil) { text in
                            if let browser {
                                guard browser.selectedTab.id == target else { return false }
                                return browser.sendAccessoryInput(.text(text), to: target)
                            }
                            return display.pasteFromSharedAccessory(text, target: target)
                        }
                        .id(target)
                        .offset(x: pasteFrame.minX, y: pasteFrame.minY)
                    }
                }
                .confirmationDialog("keyboard.shortcuts", isPresented: $editingCommands) {
                    Button("action.select.all") { edit(.a, target) }
                    Button("action.cut") { edit(.x, target) }
                    Button("action.copy") { edit(.c, target) }
                    Button("action.paste") { edit(.v, target) }
                    Button("action.undo") { edit(.z, target) }
                    Button("menu.edit.redo") { edit(.z, target, shift: true) }
                }
            }
        }
        .onReceive(browser?.$selectedTab.map(\.id).eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { id in
            if browserTab != id { browserTab = id }
        }
        .onReceive(browser?.selectedTab.splitKeyboard?.$accessoryModifiers.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) {
            if browserModifiers != $0 { browserModifiers = $0 }
        }
        .onChange(of: target) { editingCommands = false }
    }

    private func edit(_ key: GuestInputFrame.Key, _ target: UUID, shift: Bool = false) {
        browser?.sendAccessoryInput(.key(key, modifiers: shift ? [.shift, .command] : [.command]), to: target)
    }

    private func activate(_ key: String, target: UUID) {
        if let browser {
            guard browser.selectedTab.id == target else { return }
        } else {
            guard terminalWritable, display.acceptsSharedAccessory(target: target) else { return }
        }
        switch key {
        case "OpenCustom", "OpenSystem":
            if browser == nil { display.performSharedAccessoryKey(key, target: target) }
            setMode(key == "OpenCustom" ? .custom : .system)
            browser?.focusAccessoryEditor(in: target)
        case "keyboard": setMode(.closed)
        default:
            if let browser {
                if key == "shortcuts" { editingCommands = true }
                else if key == "HoldCtrl" { editingCommands = true }
                else { browser.performAccessoryKey(key, in: target) }
            } else { display.performSharedAccessoryKey(key, target: target) }
        }
    }
}

@MainActor
private struct SplitAccessory: UIViewRepresentable {
    let target: UUID
    let mode: TerminalPhoneKeyboardMode
    let browser: Bool
    let enabled: Bool
    let keys: [String]
    let delay: Int
    let modifiers: [String: String]
    let action: (String) -> Void
    let layout: (CGFloat, CGRect) -> Void

    final class WebView: WKWebView {
        var resized: (() -> Void)?
        override var canBecomeFirstResponder: Bool { false }
        override func becomeFirstResponder() -> Bool { false }
        override func layoutSubviews() { super.layoutSubviews(); resized?() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); resized?() }
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var row: SplitAccessory
        weak var web: WebView?
        var ready = false
        var configuration: NSDictionary?
        var token = UUID().uuidString
        private var keyboardVisible: Bool?

        init(_ row: SplitAccessory) {
            self.row = row
            super.init()
            for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                         UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                         UIResponder.keyboardDidHideNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)), name: name, object: nil)
            }
        }

        @objc private func keyboardChanged(_ notification: Notification) {
            guard let window = web?.window, let screen = window.windowScene?.screen else { return }
            if let source = notification.object as? UIScreen, source !== screen { return }
            if let frame = notification.keyboardEndFrame(in: window) {
                keyboardVisible = !window.bounds.intersection(frame).isEmpty
            } else if notification.name == UIResponder.keyboardDidHideNotification {
                keyboardVisible = false
            }
            configure()
        }

        private func hasDockedKeyboard(_ web: UIView, in window: UIWindow) -> Bool {
            // UIKit lays out the hosting controller's keyboard guide even when UIWindow's guide is empty.
            var responder: UIResponder? = web
            while let current = responder {
                if let controller = current as? UIViewController, let view = controller.viewIfLoaded, view.window === window {
                    let frame = view.convert(view.keyboardLayoutGuide.layoutFrame, to: window)
                    if window.bounds.intersection(frame).height > window.safeAreaInsets.bottom + 1 { return true }
                }
                responder = current.next
            }
            return false
        }

        func configure() {
            guard ready, let web, let window = web.window, !web.bounds.isEmpty else { return }
            let bounds = web.bounds
            let safe = TerminalKeyboardInsets.inWindow(window, keyboard: web.convert(bounds, to: window))
            let system = row.mode == .system && (keyboardVisible == true || hasDockedKeyboard(web, in: window))
            let configuration: NSDictionary = [
                "token": token, "system": system, "browser": row.browser, "enabled": row.enabled, "keys": row.keys,
                "width": window.bounds.width, "height": window.bounds.height, "viewportWidth": bounds.width,
                "safeInsets": ["left": safe.left, "right": safe.right, "bottom": system ? 0 : safe.bottom],
                "isPad": window.traitCollection.userInterfaceIdiom == .pad, "delay": row.delay,
                "ctrl": row.modifiers["ctrl"] ?? "", "alt": row.modifiers["alt"] ?? ""
            ]
            guard self.configuration != configuration else { return }
            self.configuration = configuration
            web.callAsyncJavaScript("window.splitAccessory.configure(config)", arguments: ["config": configuration], in: nil, in: .page)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.webView === web,
                  let payload = message.body as? [String: Any] else { return }
            if payload["type"] as? String == "ready" { ready = true; configure(); return }
            guard web?.window != nil, payload["token"] as? String == token else { return }
            if payload["type"] as? String == "key", let key = payload["key"] as? String, row.enabled {
                row.action(key)
            } else if payload["type"] as? String == "layout", let height = payload["height"] as? CGFloat,
                      let x = payload["x"] as? CGFloat, let y = payload["y"] as? CGFloat,
                      let width = payload["w"] as? CGFloat, let h = payload["h"] as? CGFloat,
                      (1...200).contains(height) {
                row.layout(height, CGRect(x: x, y: y, width: width, height: h))
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: "splitAccessory")
        configuration.userContentController.addUserScript(TerminalKeyboardLocalization.script)
        configuration.userContentController.addUserScript(ProgrammingAccessory.terminalScript)
        let web = WebView(frame: .zero, configuration: configuration)
        context.coordinator.web = web
        web.resized = { [weak coordinator = context.coordinator] in coordinator?.configure() }
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        web.isOpaque = false
        web.backgroundColor = .clear
        web.accessibilityIdentifier = "terminal.split.accessory"
        if let assets = Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle") {
            web.loadFileURL(assets.appendingPathComponent("split-accessory.html"), allowingReadAccessTo: assets)
        }
        return web
    }

    func updateUIView(_ web: WebView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.row.target != target || coordinator.row.mode != mode || coordinator.row.enabled != enabled {
            coordinator.token = UUID().uuidString
        }
        coordinator.row = self
        coordinator.configure()
    }

    static func dismantleUIView(_ web: WebView, coordinator: Coordinator) {
        coordinator.web = nil
        web.resized = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "splitAccessory")
    }
}
