import SwiftUI
import UIKit

@MainActor
struct ScreenDictationDraft: View {
    let screen: GuestConnectionModel
    var openWithSystemKeyboard = false
    let originalGrant: UUID
    var onControlsHeightChange: (CGFloat) -> Void = { _ in }
    let onClose: () -> Void

    var body: some View {
        VoiceDraftEditor(identifierPrefix: "screen.dictation", openWithSystemKeyboard: openWithSystemKeyboard, keyboardScope: .screen,
                         onControlsHeightChange: { _, height in onControlsHeightChange(height) }, onCancel: onClose) { draft in
            await Self.insert(draft, on: screen, grant: originalGrant)
        }
    }

    static func insert(_ text: String, on screen: GuestConnectionModel, grant: UUID) async -> Bool {
        guard !Task.isCancelled, screen.draftInputGrant == grant else { return false }
        // Inserting a draft must not turn dictated or pasted line breaks into Return key presses.
        let frames = ScreenKeyboardResponder.frames(forCommittedText: text).filter {
            if case .text = $0 { return true }
            return false
        }
        guard !frames.isEmpty else { return false }
        screen.accessoryInput.releaseAll()
        for (index, frame) in frames.enumerated() {
            if index > 0 && frames.count > 3 {
                do { try await Task.sleep(for: ScreenKeyboardResponder.pasteInterval) } catch { return false }
            }
            guard !Task.isCancelled, screen.draftInputGrant == grant else { return false }
            screen.enqueueRemoteControl(frame)
        }
        return screen.draftInputGrant == grant
    }
}

/// Keeps the shared screen as the keyboard target, including when only a hardware keyboard is in use.
@MainActor
struct ScreenKeyboardInput: UIViewRepresentable {
    let softwareKeyboardVisible: Bool
    var presentationRequest: UUID?
    var prefersLetterRepeat = false
    let isEnabled: Bool
    let send: (GuestInputFrame) -> Void
    var supportsDirectThreeFingerSwipes: () -> Bool = { false }
    var wakeOnInput = false
    var onKeyboardVisibilityChange: (Bool) -> Void = { _ in }
    var onSoftwareKeyboardDismissed: () -> Void = {}
    var inlineKeyboard: ScreenInlineKeyboardBridge?

    func makeUIView(context: Context) -> ScreenKeyboardResponder {
        ScreenKeyboardResponder(frame: .zero, textContainer: nil)
    }

    func updateUIView(_ view: ScreenKeyboardResponder, context: Context) {
        view.send = send
        view.wakeOnInput = wakeOnInput
        view.supportsDirectThreeFingerSwipes = supportsDirectThreeFingerSwipes
        view.onKeyboardVisibilityChange = onKeyboardVisibilityChange
        view.onSoftwareKeyboardDismissed = onSoftwareKeyboardDismissed
        view.inlineKeyboard = inlineKeyboard
        view.configure(enabled: isEnabled, softwareKeyboardVisible: softwareKeyboardVisible,
                       prefersLetterRepeat: prefersLetterRepeat, presentationRequest: presentationRequest)
        inlineKeyboard?.responder = view
    }

    static func dismantleUIView(_ view: ScreenKeyboardResponder, coordinator: ()) {
        view.configure(enabled: false, softwareKeyboardVisible: false)
        view.send = { _ in }
        view.onKeyboardVisibilityChange = { _ in }
        view.onSoftwareKeyboardDismissed = {}
    }
}

@MainActor
final class ScreenKeyboardResponder: UITextView, UITextViewDelegate {
    var supportsDirectThreeFingerSwipes: () -> Bool = { false }
    var wakeOnInput = false
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        // UIKit asks the first responder about its editing gestures even when the remote keyboard is hidden.
        let defaults = UserDefaults.standard
        if inputEnabled, !wakeOnInput, defaults.bool(forKey: ThreeFingerSwipePreferences.enabledKey),
           defaults.string(forKey: ScreenSwipeMode.preferenceKey) != ScreenSwipeMode.direct.rawValue || supportsDirectThreeFingerSwipes() {
            return .none
        }
        return super.editingInteractionConfiguration
    }
    static let pasteInterval = Duration.milliseconds(34)
    weak var inlineKeyboard: ScreenInlineKeyboardBridge?
    var send: (GuestInputFrame) -> Void = { _ in }
    var onKeyboardVisibilityChange: (Bool) -> Void = { _ in }
    var onSoftwareKeyboardDismissed: () -> Void = {}
    // Some keyboards stop repeating Delete at the beginning of the local document,
    // even when hasText is true. Keep one word boundary before the caret.
    private static let deletionContext = "\u{200B}"
    private let emptyInputView = UIView(frame: .zero)
    private enum Keyboard: String { case closed, custom, system }
    private var requestedKeyboard: Keyboard = .closed
    private var inputEnabled = false
    private var systemKeyboardIsPresented = false
    private var dismissOnKeyboardHide = false
    var allowsInlineKeyboardInput: Bool {
        inputEnabled && requestedKeyboard == .custom && window != nil
    }
    private var lastPresentationRequest: UUID?
    private var updatingComposition = false
    private var handledPresses = Set<UIPress>()
    private var pendingInput: ArraySlice<() -> Void> = []
    private var pasteSender: Task<Void, Never>?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        delegate = self
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        isScrollEnabled = false
        isAccessibilityElement = false
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        smartDashesType = .no
        smartQuotesType = .no
        smartInsertDeleteType = .no
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        inputView = emptyInputView
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShow(_:)),
                                               name: UIResponder.keyboardDidShowNotification, object: nil)
        // Replacing a visible input view can change its frame without a new show notification.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShow(_:)),
                                               name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidHide(_:)),
                                               name: UIResponder.keyboardDidHideNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if inputEnabled, window != nil { becomeFirstResponder() }
        if inlineKeyboard?.responder === self { inlineKeyboard?.keyboard?.setNeedsLayout() }
    }

    func configure(enabled: Bool, softwareKeyboardVisible: Bool, prefersLetterRepeat: Bool = false,
                   presentationRequest: UUID? = nil) {
        var keyboard = Keyboard.closed
        if enabled && softwareKeyboardVisible { keyboard = prefersLetterRepeat ? .custom : .system }
        let newRequest = keyboard != .closed && presentationRequest != lastPresentationRequest
        guard inputEnabled != enabled || requestedKeyboard != keyboard || newRequest else { return }
        if requestedKeyboard != keyboard || newRequest {
            GuestDiagnostics.record("viewer.keyboard.request \(keyboard.rawValue)")
        }
        // A show request starts a native text-input session. Reloading a focused
        // zero-height input view can leave UIKit's software keyboard suppressed.
        let startSystemSession = keyboard == .system && (requestedKeyboard != .system || newRequest)
        dismissOnKeyboardHide = false
        lastPresentationRequest = presentationRequest
        if inputEnabled, keyboard == .custom, markedTextRange != nil { unmarkText() }
        let enabling = enabled && !inputEnabled
        requestedKeyboard = keyboard
        inputEnabled = enabled
        if enabling {
            resetInputContext()
        } else if !enabled {
            handledPresses.removeAll()
            pasteSender?.cancel()
            pasteSender = nil
            pendingInput = []
            _ = resignFirstResponder()
            text = ""
        }
        // The viewer hosts the custom keyboard. Keep UIKit available for hardware
        // input and Japanese composition, showing its keyboard only in system mode.
        let nextInputView = keyboard == .system ? nil : emptyInputView
        let needsReload = inputView !== nextInputView
        if startSystemSession && isFirstResponder { resignFirstResponder() }
        if needsReload { inputView = nextInputView }
        if enabled, window != nil {
            if !isFirstResponder { becomeFirstResponder() } else if needsReload { reloadInputViews() }
        }
    }

    func afterPendingKeyboardPaste(_ action: @escaping () -> Void) {
        guard allowsInlineKeyboardInput else { return }
        afterPendingAccessoryInput(action)
    }

    func afterPendingAccessoryInput(_ action: @escaping () -> Void) {
        guard inputEnabled, window != nil else { return }
        if pasteSender != nil { pendingInput.append(action) } else { action() }
    }

    private func setSystemKeyboardPresented(_ presented: Bool) {
        guard systemKeyboardIsPresented != presented else { return }
        systemKeyboardIsPresented = presented
        GuestDiagnostics.record(presented ? "viewer.keyboard.presented system" : "viewer.keyboard.presented closed")
        onKeyboardVisibilityChange(presented)
    }

    @objc private func keyboardDidShow(_ notification: Notification) {
        guard inputEnabled, requestedKeyboard == .system, isFirstResponder, let window,
              let screen = window.windowScene?.screen else { return }
        if let source = notification.object as? UIScreen, source !== screen { return }
        if let frame = notification.keyboardEndFrame(in: window) {
            guard !window.bounds.intersection(frame).isEmpty else { return }
            dismissOnKeyboardHide = false
        } else if notification.name == UIResponder.keyboardDidShowNotification {
            dismissOnKeyboardHide = false
        }
        setSystemKeyboardPresented(true)
    }

    private func keyboardRemainsVisible(_ notification: Notification) -> Bool {
        guard let window, let frame = notification.keyboardEndFrame(in: window) else { return false }
        return !window.bounds.intersection(frame).isEmpty
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        if let source = notification.object as? UIScreen, let screen = window?.windowScene?.screen, source !== screen { return }
        dismissOnKeyboardHide = inputEnabled && requestedKeyboard == .system && systemKeyboardIsPresented
            && !keyboardRemainsVisible(notification)
    }

    @objc private func keyboardDidHide(_ notification: Notification) {
        if let source = notification.object as? UIScreen, let screen = window?.windowScene?.screen, source !== screen { return }
        // A prior keyboard (including the draft editor) may finish hiding after
        // the user has opened this keyboard. Only close the request that began hiding.
        let dismissed = dismissOnKeyboardHide && inputEnabled && requestedKeyboard == .system && !keyboardRemainsVisible(notification)
        dismissOnKeyboardHide = false
        guard dismissed || requestedKeyboard != .system else { return }
        setSystemKeyboardPresented(false)
        if dismissed { onSoftwareKeyboardDismissed() }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        if wakeOnInput {
            if inputEnabled, let markedText, !markedText.isEmpty { send(.wakeDisplay) }
            return
        }
        updatingComposition = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        updatingComposition = false
        flushCommittedText()
    }

    override func unmarkText() {
        super.unmarkText()
        flushCommittedText()
    }

    override func insertText(_ text: String) {
        guard inputEnabled else { return }
        super.insertText(text)
        flushCommittedText()
    }

    override func replace(_ range: UITextRange, withText text: String) {
        guard inputEnabled else { return }
        super.replace(range, withText: text)
        flushCommittedText()
    }

    func textViewDidChange(_ textView: UITextView) { flushCommittedText() }

    private func resetInputContext() {
        text = Self.deletionContext
        selectedTextRange = textRange(from: endOfDocument, to: endOfDocument)
    }

    private func flushCommittedText() {
        guard inputEnabled, !updatingComposition, markedTextRange == nil,
              let buffer = text, buffer != Self.deletionContext else { return }
        resetInputContext()
        if buffer.isEmpty {
            // A keyboard can delete the preceding range directly through UITextInput.
            deliver([.key(.backspace, modifiers: [])])
            return
        }
        let committed = buffer.hasPrefix(Self.deletionContext) ? String(buffer.dropFirst()) : buffer
        if wakeOnInput { send(.wakeDisplay); return }
        deliver(Self.frames(forCommittedText: committed))
    }

    static func frames(forCommittedText value: String) -> [GuestInputFrame] {
        let single = GuestInputFrame.text(value)
        if single.isValid { return [single] }
        var frames = [GuestInputFrame]()
        var chunk = ""
        var bytes = 0
        func flush() {
            if !chunk.isEmpty { frames.append(.text(chunk)) }
            chunk = ""
            bytes = 0
        }
        for character in value {
            if character.isNewline || character == "\t" {
                flush()
                frames.append(.key(character == "\t" ? .tab : .returnKey, modifiers: []))
            } else {
                let part = String(character)
                if bytes + part.utf8.count > GuestInputFrame.maximumTextBytes { flush() }
                for scalar in part.unicodeScalars where scalar.properties.generalCategory != .control {
                    let count = scalar.utf8.count
                    if bytes + count > GuestInputFrame.maximumTextBytes { flush() }
                    chunk.unicodeScalars.append(scalar)
                    bytes += count
                }
            }
        }
        flush()
        return frames
    }

    func pasteText(_ text: String, releaseModifiers: @escaping () -> Void,
                   isCurrent: @escaping () -> Bool) -> Bool {
        guard inputEnabled, !wakeOnInput, window != nil, isCurrent() else { return false }
        let frames = Self.frames(forCommittedText: text)
        guard !frames.isEmpty else { return false }
        var started = false
        deliver(frames) { [weak self] frame in
            guard let self, isCurrent() else { return }
            if !started {
                releaseModifiers()
                started = true
            }
            self.send(frame)
        }
        return true
    }

    private func deliver(_ frames: [GuestInputFrame], dispatch: ((GuestInputFrame) -> Void)? = nil) {
        guard !frames.isEmpty else { return }
        if wakeOnInput { send(.wakeDisplay); return }
        let dispatch = dispatch ?? { [weak self] in self?.send($0) }
        if pasteSender == nil, frames.count <= 3 {
            frames.forEach(dispatch)
            return
        }
        // Share this FIFO with custom key and modifier events when switching
        // keyboards during a large paste. Resolve each chord in input order.
        let actions: [() -> Void] = frames.map { frame in { dispatch(frame) } }
        if pasteSender != nil {
            pendingInput.append(contentsOf: actions)
        } else {
            // Pace larger pastes below the input channel's rate limit, preserving subsequent key order.
            pendingInput = actions.dropFirst()
            dispatch(frames[0])
            pasteSender = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: Self.pasteInterval) } catch { return }
                    guard let self, self.inputEnabled, let next = self.pendingInput.popFirst() else { return }
                    next()
                    if self.pendingInput.isEmpty {
                        self.pendingInput = []
                        self.pasteSender = nil
                        return
                    }
                }
            }
        }
    }

    override func deleteBackward() {
        guard inputEnabled else { return }
        if markedTextRange != nil || text != Self.deletionContext {
            super.deleteBackward()
        } else {
            deliver([.key(.backspace, modifiers: [])])
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var remaining = presses
        if inputEnabled && markedTextRange == nil {
            for press in presses {
                guard let key = press.key, let frame = Self.hardwareFrame(key.keyCode, flags: key.modifierFlags) else { continue }
                deliver([frame])
                handledPresses.insert(press)
                remaining.remove(press)
            }
        }
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = presses.subtracting(handledPresses)
        handledPresses.subtract(presses)
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = presses.subtracting(handledPresses)
        handledPresses.subtract(presses)
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }

    static func hardwareFrame(_ code: UIKeyboardHIDUsage, flags: UIKeyModifierFlags) -> GuestInputFrame? {
        if flags == .control, let letter = controlLetters[code] {
            return .key(letter, modifiers: [.control])
        }
        let key: GuestInputFrame.Key
        switch code {
        case .keyboardReturnOrEnter, .keypadEnter: key = .returnKey
        case .keyboardTab: key = .tab
        case .keyboardEscape: key = .escape
        case .keyboardDeleteOrBackspace: key = .backspace
        case .keyboardDeleteForward: key = .delete
        case .keyboardLeftArrow: key = .leftArrow
        case .keyboardRightArrow: key = .rightArrow
        case .keyboardUpArrow: key = .upArrow
        case .keyboardDownArrow: key = .downArrow
        case .keyboardHome: key = .home
        case .keyboardEnd: key = .end
        case .keyboardPageUp: key = .pageUp
        case .keyboardPageDown: key = .pageDown
        default: return nil // UIKit handles printable characters, layout, and IME composition.
        }
        var modifiers = [GuestInputFrame.Modifier]()
        if flags.contains(.shift) { modifiers.append(.shift) }
        if flags.contains(.control) { modifiers.append(.control) }
        if flags.contains(.alternate) { modifiers.append(.option) }
        if flags.contains(.command) { modifiers.append(.command) }
        return .key(key, modifiers: modifiers)
    }

    private static let controlLetters: [UIKeyboardHIDUsage: GuestInputFrame.Key] = [
        .keyboardC: .c, .keyboardD: .d, .keyboardZ: .z, .keyboardL: .l, .keyboardR: .r,
        .keyboardA: .a, .keyboardE: .e, .keyboardU: .u, .keyboardK: .k, .keyboardW: .w
    ]
}
