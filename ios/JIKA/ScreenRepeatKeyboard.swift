import Combine
import SwiftUI
import UIKit
import WebKit

/// This web view renders keys. Its touch and accessibility actions must leave the input target focused.
@MainActor
private final class KeyboardPanelWebView: WKWebView {
    override var canBecomeFirstResponder: Bool { false }
    override func becomeFirstResponder() -> Bool { false }
}

@MainActor
private final class ScreenKeyboardReceiver: NSObject, WKScriptMessageHandler {
    weak var keyboard: ScreenRepeatKeyboard?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let payload = message.body as? [String: Any] else { return }
        keyboard?.receive(payload)
    }
}

@MainActor
final class ScreenInlineKeyboardBridge {
    weak var responder: ScreenKeyboardResponder? {
        didSet { keyboard?.resume() }
    }
    // Keep the loaded local document during system-keyboard and closed modes.
    // The viewer releases it when the screen-sharing presentation ends.
    var keyboard: ScreenRepeatKeyboard?
}

@MainActor
struct ScreenInlineKeyboard: UIViewRepresentable {
    let input: ScreenAccessoryInput
    let bridge: ScreenInlineKeyboardBridge
    let showSystemKeyboard: () -> Void
    let hideKeyboard: () -> Void
    let updateHeight: (CGFloat) -> Void
    var showRenderedKeys: (Bool) -> Void = { _ in }
    var definition: [String: Any]?
    var supportsDefinitionInput = false

    func makeUIView(context: Context) -> ScreenRepeatKeyboard {
        let view: ScreenRepeatKeyboard
        if let reusable = bridge.keyboard, reusable.window == nil {
            view = reusable
        } else {
            view = ScreenRepeatKeyboard(send: input.send)
        }
        view.accessibilityIdentifier = "screen.keyboard.custom"
        view.acceptsInput = { [weak bridge, weak view] in
            guard let bridge, let view, bridge.keyboard === view else { return false }
            return bridge.responder?.allowsInlineKeyboardInput == true
        }
        view.afterPendingPaste = { [weak bridge] action in
            bridge?.responder?.afterPendingKeyboardPaste(action)
        }
        bridge.keyboard = view
        return view
    }

    func updateUIView(_ view: ScreenRepeatKeyboard, context: Context) {
        view.heightChanged = updateHeight
        view.renderedKeysChanged = showRenderedKeys
        view.updateControls(input: input, showSystemKeyboard: showSystemKeyboard, hideKeyboard: hideKeyboard)
        view.setKeyboardDefinition(definition, supportsDefinitionInput: supportsDefinitionInput)
    }

    static func dismantleUIView(_ view: ScreenRepeatKeyboard, coordinator: ()) {
        view.heightChanged = { _ in }
        view.renderedKeysChanged = { _ in }
        view.acceptsInput = { false }
        view.cancelRepeating()
        view.updateControls(input: nil, showSystemKeyboard: {}, hideKeyboard: {})
    }
}

/// The screen viewer owns this panel's position and height in the app window.
@MainActor
final class ScreenRepeatKeyboard: UIView, WKNavigationDelegate {
    typealias Modifier = GuestInputFrame.Modifier

    private let webView: WKWebView
    private let scope: TerminalKeyboardPreferences.Scope
    private let fallbackInput: ScreenAccessoryInput
    private weak var accessoryInput: ScreenAccessoryInput?
    private var input: ScreenAccessoryInput { accessoryInput ?? fallbackInput }
    private var subscriptions = Set<AnyCancellable>()
    private var showSystem: () -> Void = {}
    private var hide: () -> Void = {}
    private var definition: [String: Any]?
    private var definitionTarget = "screen"
    private(set) var sendingDefinitionAction = false
    private var supportsDefinitionInput = false
    private let controlsOwner = UUID()
    var acceptsInput: () -> Bool = { true }
    var heightChanged: (CGFloat) -> Void = { _ in }
    var maximumLayoutHeight: CGFloat? {
        didSet { if maximumLayoutHeight != oldValue { setNeedsLayout() } }
    }
    var renderedKeysChanged: (Bool) -> Void = { _ in }
    var afterPendingPaste: (@escaping () -> Void) -> Void = { $0() }
    var showLocalEditingCommands: (() -> Void)?
    private(set) var isReady = false

    private var loadingStarted = false
    private var documentReady = false
    // A visibility or geometry change invalidates pending input, but keeps page history.
    private var definitionSession = 0
    private weak var pageOwner: ScreenAccessoryInput?
    private var session = 0
    private var suspended = false
    private var foreground = true
    static let initialHeight: CGFloat = 180
    private var height = ScreenRepeatKeyboard.initialHeight
    private var previewHeadroom: CGFloat = 0
    private var lastConfiguration: NSDictionary?
    private struct InputGeometry: Equatable {
        var display: KeyboardLayoutDisplay
        var windowSize: CGSize
        var viewportWidth: CGFloat
        var safeInsets: UIEdgeInsets
        var full: Bool
    }
    private var lastInputGeometry: InputGeometry?
    private var lastModes: [String: String]?
    private var canAct: Bool {
        foreground && !suspended && window != nil && !isHidden && isUserInteractionEnabled && acceptsInput()
    }

    init(scope: TerminalKeyboardPreferences.Scope = .screen, preservesEditorFocus: Bool = false,
         send: @escaping (GuestInputFrame) -> Void) {
        self.scope = scope
        fallbackInput = ScreenAccessoryInput(send: send)
        let receiver = ScreenKeyboardReceiver()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.dataDetectorTypes = []
        configuration.userContentController.addUserScript(TerminalKeyboardLocalization.script)
        configuration.userContentController.add(receiver, name: "screenKeyboard")
        if preservesEditorFocus {
            webView = KeyboardPanelWebView(frame: .zero, configuration: configuration)
        } else {
            webView = WKWebView(frame: .zero, configuration: configuration)
        }
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: height))
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = UIColor(JIKAStyle.canvas)
        receiver.keyboard = self
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsLinkPreview = false
        addSubview(webView)
        observeInput()
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        notifications.addObserver(self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func loadKeyboard() {
        guard let assets = Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle") else { return }
        loadingStarted = true
        webView.loadFileURL(assets.appendingPathComponent("screen-keyboard.html"), allowingReadAccessTo: assets)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        documentReady = false
        loadingStarted = false
        isReady = false
        renderedKeysChanged(false)
        invalidateSession()
        setNeedsLayout()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: height)
    }

    override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
        var size = super.systemLayoutSizeFitting(targetSize)
        size.height = height
        return size
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        // The transparent strip can paint over the content above the keyboard.
        // UIKit still hit-tests this parent using just the actual keyboard bounds.
        var viewport = bounds
        viewport.origin.y -= previewHeadroom
        viewport.size.height += previewHeadroom
        if webView.frame != viewport { webView.frame = viewport }
        if loadingStarted { configurePage() } else { loadKeyboard() }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            isReady = false
            cancelRepeating()
        } else {
            lastConfiguration = nil
            setNeedsLayout()
            resume()
        }
    }

    override var isHidden: Bool {
        didSet {
            guard oldValue != isHidden else { return }
            if isHidden { cancelRepeating() } else { resume() }
        }
    }

    override var isUserInteractionEnabled: Bool {
        didSet {
            guard oldValue != isUserInteractionEnabled else { return }
            if isUserInteractionEnabled { resume() } else { cancelRepeating() }
        }
    }

    @objc private func willResignActive() {
        foreground = false
        cancelRepeating()
    }

    @objc private func didBecomeActive() {
        foreground = true
        resume()
    }

    private func invalidateSession(enteringDefinition: Bool = false) {
        session += 1
        lastConfiguration = nil
        lastModes = nil
        if definition != nil || enteringDefinition { input.releaseAll(from: controlsOwner) }
        else { input.setPressedModifiers([]) }
    }

    func setKeyboardDefinition(_ definition: [String: Any]?, target: String = "screen", supportsDefinitionInput: Bool = false) {
        let available = scope == .screen && target == "screen" && supportsDefinitionInput
        let sameDefinition = (self.definition as NSDictionary?) == (definition as NSDictionary?)
        guard !sameDefinition || definitionTarget != target || self.supportsDefinitionInput != available else { return }
        invalidateSession(enteringDefinition: definition != nil)
        self.definition = definition
        definitionTarget = target
        self.supportsDefinitionInput = available
        configurePage()
    }

    func cancelRepeating() {
        guard !suspended else { return }
        suspended = true
        invalidateSession()
        if documentReady { webView.evaluateJavaScript("window.screenKeyboard.cancel()") }
        configurePage()
    }

    func resume() {
        suspended = false
        configurePage()
    }

    func updateControls(input: ScreenAccessoryInput?, showSystemKeyboard: @escaping () -> Void, hideKeyboard: @escaping () -> Void) {
        showSystem = showSystemKeyboard
        hide = hideKeyboard
        if accessoryInput !== input {
            invalidateSession()
            if let input, pageOwner !== input {
                definitionSession += 1
                pageOwner = input
            }
            accessoryInput = input
            observeInput()
        }
        configurePage()
        refreshModes()
    }

    private func observeInput() {
        subscriptions.removeAll()
        input.objectWillChange.sink { [weak self] in
            Task { @MainActor [weak self] in self?.refreshModes() }
        }.store(in: &subscriptions)
        input.pressedModifiersConsumed.sink { [weak self] in
            guard let self, canAct, documentReady else { return }
            webView.evaluateJavaScript("window.screenKeyboard.consumeHeld()")
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.setNeedsLayout() }
            .store(in: &subscriptions)
    }

    private var modes: [String: String] {
        Dictionary(uniqueKeysWithValues: Modifier.allCases.map { modifier in
            let mode: String
            switch input.state(of: modifier) {
            case .off: mode = "off"
            case .once: mode = "once"
            case .locked: mode = "locked"
            }
            return (modifier.rawValue, mode)
        })
    }

    private func refreshModes(acknowledging tapID: Int? = nil) {
        guard documentReady, lastConfiguration != nil else { return }
        let modes = self.modes
        guard modes != lastModes || tapID != nil else { return }
        lastModes = modes
        var update: [String: Any] = ["modes": modes, "session": session]
        update["tapID"] = tapID
        webView.callAsyncJavaScript("window.screenKeyboard.setModifiers(update)", arguments: ["update": update],
                                    in: nil, in: .page, completionHandler: nil)
    }

    private func configurePage() {
        guard documentReady, let window, bounds.width > 0 else { return }
        let safe = TerminalKeyboardInsets.inWindow(window, keyboard: convert(bounds, to: window))
        let display = KeyboardLayoutDisplay(window: window, availableHeight: maximumLayoutHeight)
        let full = display.horizontal ? TerminalKeyboardPreferences.landscapeFull : TerminalKeyboardPreferences.portraitFull
        let geometry = InputGeometry(display: display, windowSize: window.bounds.size, viewportWidth: bounds.width,
                                     safeInsets: safe, full: full)
        if definition != nil, let lastInputGeometry, geometry != lastInputGeometry {
            // Discard old presses, including those queued behind an asynchronous paste.
            invalidateSession()
        }
        lastInputGeometry = geometry
        let insets: [String: CGFloat] = [
            "left": safe.left, "right": safe.right, "bottom": safe.bottom
        ]
        var values: [String: Any] = [
            "width": window.bounds.width, "height": window.bounds.height, "viewportWidth": bounds.width,
            "isPad": display.isPad, "display": display.json,
            "safeInsets": insets, "enabled": canAct, "session": session, "definitionSession": definitionSession,
            "portraitFull": TerminalKeyboardPreferences.portraitFull,
            "landscapeFull": TerminalKeyboardPreferences.landscapeFull,
            "screenSharing": scope == .screen,
            "definitionTarget": definitionTarget, "supportsDefinitionHolds": supportsDefinitionInput,
            "supportsDefinitionJIS": supportsDefinitionInput,
            "repeatDelayMs": TerminalKeyboardPreferences.repeatDelayMilliseconds(for: scope)
        ]
        values["definition"] = definition
        let configuration = values as NSDictionary
        guard configuration != lastConfiguration else { return }
        lastConfiguration = configuration
        let modes = self.modes
        values["modifiers"] = modes
        lastModes = modes
        let configuredSession = session
        webView.callAsyncJavaScript("""
            window.screenKeyboard.configure(configuration);
            const firstKey = document.querySelector('#terminal-custom-keys button');
            return !!firstKey && firstKey.getBoundingClientRect().width > 0;
            """, arguments: ["configuration": values],
                                    in: nil, in: .page) { [weak self] result in
            guard let self, self.session == configuredSession, self.window != nil else { return }
            let rendered: Bool
            if case let .success(value) = result { rendered = value as? Bool == true } else { rendered = false }
            if self.isReady != rendered {
                self.isReady = rendered
                if rendered { GuestDiagnostics.record("viewer.keyboard.inline-rendered") }
                self.renderedKeysChanged(rendered)
            }
        }
    }

    fileprivate func receive(_ payload: [String: Any]) {
        guard let type = payload["type"] as? String else { return }
        if type == "ready" {
            documentReady = true
            lastConfiguration = nil
            configurePage()
            return
        }
        guard payload["session"] as? Int == session else { return }
        if type == "height" {
            guard let number = payload["height"] as? NSNumber,
                  let headroom = payload["previewHeadroom"] as? NSNumber else { return }
            let requested = CGFloat(truncating: number).rounded(.up)
            let headroomHeight = CGFloat(truncating: headroom)
            guard requested.isFinite, requested > 0, requested <= (window?.bounds.height ?? 0),
                  headroomHeight.isFinite, (0...requested).contains(headroomHeight) else { return }
            previewHeadroom = headroomHeight
            setNeedsLayout()
            height = requested
            invalidateIntrinsicContentSize()
            heightChanged(requested)
            return
        }
        guard canAct else { configurePage(); return }
        if type == "action" {
            switch payload["action"] as? String {
            case "Hide":
                cancelRepeating()
                hide()
            case "System":
                cancelRepeating()
                showSystem()
            case "Shortcuts", "Menu":
                if let showLocalEditingCommands { showLocalEditingCommands() } else { input.toggleCommands() }
            default: break
            }
            return
        }
        let sourceSession = session
        afterPendingPaste { [weak self] in
            guard let self, self.session == sourceSession else { return }
            guard self.canAct else { self.configurePage(); return }
            self.receiveInput(type, payload)
        }
    }

    private func receiveInput(_ type: String, _ payload: [String: Any]) {
        switch type {
        case "definitionAction":
            guard definition != nil, let action = payload["action"] as? [String: Any] else { return }
            // A split terminal receives input in a separate web view. Identify the board
            // the user actually touched, including a temporary number-row selection.
            sendingDefinitionAction = true
            defer { sendingDefinitionAction = false }
            let consuming = payload["continued"] as? Bool != true
            if let text = action["text"] as? String {
                if definitionTarget == "screen" {
                    for frame in ScreenKeyboardResponder.frames(forCommittedText: text) {
                        if case .text(let literal) = frame { input.sendLiteral(literal, consuming: consuming) }
                        else { input.performCommand(frame, consuming: consuming) }
                    }
                } else {
                    input.sendLiteral(text, local: true, consuming: consuming)
                }
            } else if let code = action["key"] as? String, let key = GuestInputFrame.Key(keyboardCode: code) {
                guard definitionTarget != "screen" || supportsDefinitionInput || key.legacyDefinitionKey else { return }
                if definitionTarget != "screen", key == .jisEisu || key == .jisKana { return }
                let flags = modifiers(action["modifiers"])
                input.performCommand(.key(key, modifiers: flags), consuming: consuming)
            }
            refreshModes(acknowledging: payload["tapID"] as? Int)
        case "definitionReset":
            input.releaseAll(from: controlsOwner)
            refreshModes(acknowledging: payload["tapID"] as? Int)
        case "definitionHeld":
            guard definition != nil, supportsDefinitionInput,
                  let codes = payload["keys"] as? [String], let buttons = payload["mouse"] as? [String] else { return }
            let keys = codes.compactMap(GuestInputFrame.Key.init(keyboardCode:))
            let mouse = buttons.compactMap(GuestInputFrame.MouseButton.init(rawValue:))
            guard keys.count == codes.count, mouse.count == buttons.count else { return }
            input.setHeldControls(.init(keys: keys, mouse: mouse), owner: controlsOwner)
        case "key":
            guard let key = payload["key"] as? String else { return }
            sendKey(key, shifted: payload["shifted"] as? String, held: modifiers(payload["held"]))
        case "modifier":
            guard let name = payload["modifier"] as? String, let modifier = Modifier(rawValue: name),
                  let count = payload["count"] as? Int, count == 1 || count == 2 else { return }
            // A click on the remote surface may already have consumed the first tap.
            let tapCount = input.state(of: modifier) == .off ? 1 : count
            input.tap(modifier, count: tapCount, showCommands: false)
            refreshModes(acknowledging: payload["tapID"] as? Int)
        case "held":
            input.setPressedModifiers(modifiers(payload["modifiers"]))
        default: break
        }
    }

    private func modifiers(_ value: Any?) -> [Modifier] {
        let names = value as? [String] ?? []
        return Modifier.allCases.filter { names.contains($0.rawValue) }
    }

    private static let namedKeys: [String: GuestInputFrame.Key] = [
        "Esc": .escape, "Tab": .tab, "ShiftTab": .tab, "Enter": .returnKey, "Space": .space,
        "Backspace": .backspace, "Delete": .delete, "Left": .leftArrow, "Right": .rightArrow,
        "Up": .upArrow, "Down": .downArrow, "Home": .home, "End": .end,
        "PageUp": .pageUp, "PageDown": .pageDown
    ]

    private func sendKey(_ key: String, shifted: String?, held: [Modifier]) {
        var flags = Set(held)
        if let named = Self.namedKeys[key] {
            if key == "ShiftTab" { flags.insert(.shift) }
            input.send(.key(named, modifiers: Modifier.allCases.filter(flags.contains)))
        } else {
            guard let ascii = GuestInputFrame.Key.fromASCII(key) else { return }
            let shift = flags.contains(.shift) || input.state(of: .shift) != .off
            let chord = [Modifier.command, .control, .option].contains { flags.contains($0) || input.state(of: $0) != .off }
            // Letter strokes compose with the selected Mac input source. Plain symbols
            // retain their printed meaning on both JIS and ANSI hardware layouts.
            if chord || key.first?.isLetter == true {
                if ascii.shifted { flags.insert(.shift) }
                input.send(.key(ascii.key, modifiers: Modifier.allCases.filter(flags.contains)))
            } else {
                let text = shift ? (shifted ?? key) : key
                guard GuestInputFrame.Key.fromASCII(text) != nil else { return }
                input.sendLiteral(text)
            }
        }
        refreshModes()
    }
}
