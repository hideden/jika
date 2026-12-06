import SwiftUI
import WebKit

/// The split keyboard edits the current browser tab's field or the focused frame in its page.
@MainActor
final class BrowserKeyboardInput: NSObject, ObservableObject, WKScriptMessageHandler {
    private let world = WKContentWorld.world(name: "JIKA.browser.keyboard")
    private var frame: WKFrameInfo?
    private var focusedDocument: String?
    @Published private(set) var accessoryModifiers: Set<GuestInputFrame.Modifier> = []
    weak var webView: BrowserKeyboardWebView?
    weak var field: BrowserKeyboardTextField.Editor?
    var usesJIKAKeyboard = false {
        didSet { if usesJIKAKeyboard != oldValue { resetAccessoryModifiers() } }
    }
    var requestKeyboard: (() -> Void)? {
        didSet { if requestKeyboard == nil { resetAccessoryModifiers() } }
    }

    func install(in controller: WKUserContentController) {
        controller.add(self, contentWorld: world, name: "browserEditor")
        controller.addUserScript(WKUserScript(source: Self.editorScript, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: false, in: world))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView, message.webView === webView, webView.window != nil, let requestKeyboard,
              let event = message.body as? [String: Any], let document = event["document"] as? String,
              let focused = event["focused"] as? Bool else { return }
        if !focused {
            // An iframe can finish blurring after another frame has already acquired focus.
            if document == focusedDocument { clearPageFocus() }
            return
        }
        focusedDocument = document
        frame = message.frameInfo
        requestKeyboard()
    }

    private func clearPageFocus() {
        focusedDocument = nil
        frame = nil
        resetAccessoryModifiers()
    }

    fileprivate func resetAccessoryModifiers() {
        if !accessoryModifiers.isEmpty { accessoryModifiers.removeAll() }
    }

    func dismiss() {
        clearPageFocus()
        field?.resignFirstResponder()
        webView?.endEditing(true)
    }

    var hasEditor: Bool {
        field?.isFirstResponder == true || (frame != nil && webView?.window != nil)
    }

    func send(_ input: GuestInputFrame) {
        guard usesJIKAKeyboard else { return }
        sendAccessoryInput(input)
    }

    func performAccessoryKey(_ id: String) {
        guard requestKeyboard != nil, hasEditor else { return }
        let action = ScreenClosedRowAction(id: id)
        if case .modifier(let modifier) = action {
            if !accessoryModifiers.insert(modifier).inserted { accessoryModifiers.remove(modifier) }
            return
        }
        let modifiers = GuestInputFrame.Modifier.allCases.filter(accessoryModifiers.contains)
        resetAccessoryModifiers()
        switch action {
        case let .key(key):
            sendAccessoryInput(.key(key, modifiers: modifiers))
        case let .chord(key, extra):
            sendAccessoryInput(.key(key, modifiers: GuestInputFrame.Modifier.allCases.filter {
                modifiers.contains($0) || extra.contains($0)
            }))
        case nil:
            if let ascii = GuestInputFrame.Key.fromASCII(id) {
                if modifiers.isEmpty { sendAccessoryInput(.text(id)) }
                else { sendAccessoryInput(.key(ascii.key, modifiers: modifiers + (ascii.shifted ? [.shift] : []))) }
            } else if id == "insert" || (1...12).contains(where: { id == "f" + String($0) }) {
                sendWebKey(id == "insert" ? "Insert" : id.uppercased(), literal: false, modifiers: modifiers)
            }
        default: break
        }
    }

    @discardableResult
    func sendAccessoryInput(_ input: GuestInputFrame) -> Bool {
        guard requestKeyboard != nil, hasEditor else { return false }
        if let field, field.isFirstResponder {
            field.send(input)
            return true
        }
        switch input {
        case .text(let text):
            sendWebKey(text, literal: true, modifiers: [])
        case let .key(key, modifiers):
            if modifiers.contains(.command), let responder = webView?.editorResponder, frame != nil {
                switch key {
                case .c: responder.copy(nil); return true
                case .x: responder.cut(nil); return true
                case .v: responder.paste(nil); return true
                default: break
                }
            }
            sendWebKey(key.printableText(shifted: modifiers.contains(.shift)) ?? key.rawValue,
                       literal: false, modifiers: modifiers)
        default: return false
        }
        return true
    }

    private func sendWebKey(_ key: String, literal: Bool, modifiers: [GuestInputFrame.Modifier]) {
        guard field?.isFirstResponder != true, let webView, webView.window != nil, let frame else { return }
        let arguments: [String: Any] = ["key": key, "literal": literal, "modifiers": modifiers.map(\.rawValue)]
        webView.callAsyncJavaScript("globalThis.jikaEdit(key, literal, modifiers)", arguments: arguments,
                                    in: frame, in: world, completionHandler: nil)
    }

    private static let editorScript = """
        (() => {
            function editor() {
                let el = document.activeElement;
                while (el?.shadowRoot?.activeElement) el = el.shadowRoot.activeElement;
                if (!el || el.disabled || el.readOnly) return null;
                return el.isContentEditable || el instanceof HTMLTextAreaElement ||
                    el instanceof HTMLInputElement && ['text','search','tel','url','email','password','number'].includes(el.type)
                    ? el : null;
            }
            let focusedEditor;
            const documentID = crypto.getRandomValues(new Uint32Array(4)).join('.');
            const report = focused => window.webkit.messageHandlers.browserEditor.postMessage({document: documentID, focused});
            function request(event) {
                if (event.isTrusted && editor() && event.composedPath().includes(editor())) {
                    focusedEditor = editor();
                    report(true);
                }
            }
            document.addEventListener('focusout', () => {
                if (focusedEditor) { focusedEditor = null; report(false); }
            }, true);
            document.addEventListener('focusin', request, true);
            document.addEventListener('click', request, true);
            const names = {returnKey:'Enter', space:' ', tab:'Tab', escape:'Escape', backspace:'Backspace',
                delete:'Delete', insert:'Insert', leftArrow:'ArrowLeft', rightArrow:'ArrowRight', upArrow:'ArrowUp', downArrow:'ArrowDown',
                home:'Home', end:'End', pageUp:'PageUp', pageDown:'PageDown'};
            globalThis.jikaEdit = (value, literal, modifiers) => {
                const el = editor();
                if (!el || el !== focusedEditor) return;
                const exec = (command, text = '') => document.execCommand(command, false, text);
                if (literal) { exec('insertText', value); return; }
                const key = names[value] ?? value;
                const shift = modifiers.includes('shift'), cmd = modifiers.includes('command');
                const ctrl = modifiers.includes('control'), alt = modifiers.includes('option');
                const event = type => new KeyboardEvent(type, {key, bubbles:true, composed:true, cancelable:true,
                    shiftKey:shift, metaKey:cmd, ctrlKey:ctrl, altKey:alt});
                if (el.dispatchEvent(event('keydown')) && el === editor()) {
                    if (cmd && key.toLowerCase() === 'a') exec('selectAll');
                    else if (cmd && key.toLowerCase() === 'z') exec(shift ? 'redo' : 'undo');
                    else if (key.startsWith('Arrow') || ['Home','End','PageUp','PageDown'].includes(key)) {
                        const backward = ['ArrowLeft','ArrowUp','Home','PageUp'].includes(key);
                        const horizontal = ['ArrowLeft','ArrowRight'].includes(key);
                        const unit = horizontal ? (cmd ? 'lineboundary' : alt ? 'word' : 'character') :
                            ['ArrowUp','ArrowDown'].includes(key) ? (cmd ? 'documentboundary' : 'line') :
                            ['Home','End'].includes(key) ? 'lineboundary' : 'documentboundary';
                        getSelection()?.modify(shift ? 'extend' : 'move', backward ? 'backward' : 'forward', unit);
                    } else if (!cmd && !ctrl && !alt) {
                        switch (key) {
                        case 'Backspace': exec('delete'); break;
                        case 'Delete': exec('forwardDelete'); break;
                        case 'Enter':
                            if (el instanceof HTMLInputElement) el.form?.requestSubmit();
                            else exec('insertLineBreak');
                            break;
                        case 'Tab': {
                            const fields = [...el.getRootNode().querySelectorAll('input,textarea,select,button,a[href],[contenteditable],[tabindex]')]
                                .filter(node => !node.disabled && node.tabIndex >= 0 && node.getClientRects().length);
                            const index = fields.indexOf(el) + (shift ? -1 : 1);
                            fields[index]?.focus();
                            break;
                        }
                        default: if ([...key].length === 1) exec('insertText', key);
                        }
                    }
                }
                el.dispatchEvent(event('keyup'));
            };
        })();
        """
}

@MainActor
final class BrowserKeyboardWebView: WKWebView {
    private let emptyKeyboard = UIView(frame: .zero)
    var usesJIKAKeyboard = false {
        didSet { if oldValue != usesJIKAKeyboard { editorResponder?.reloadInputViews() } }
    }
    // WebKit supplies an input view for pickers. Leave those controls in charge of their own input.
    override var inputView: UIView? { super.inputView ?? (usesJIKAKeyboard ? emptyKeyboard : nil) }
    override var inputAccessoryView: UIView? { usesJIKAKeyboard && super.inputView == nil ? nil : super.inputAccessoryView }

    var editorResponder: UIView? {
        func firstResponder(in view: UIView) -> UIView? {
            if view.isFirstResponder { return view }
            for child in view.subviews {
                if let result = firstResponder(in: child) { return result }
            }
            return nil
        }
        return firstResponder(in: self)
    }
}

/// UIKit retains the selection when switching between the split keyboard and the system IME.
@MainActor
struct BrowserKeyboardTextField: UIViewRepresentable {
    @Binding var text: String
    let keyboard: BrowserKeyboardInput
    let usesJIKAKeyboard: Bool
    let title: LocalizedStringResource
    let identifier: String
    let returnKey: UIReturnKeyType
    let focusRequest: Int
    let requestKeyboard: () -> Void
    let submit: () -> Void
    var endEditing: () -> Void = {}

    final class Editor: UITextField, UITextFieldDelegate {
        private let emptyKeyboard = UIView(frame: .zero)
        private let localInput = VoiceDraftLocalInput()
        var changed: (String) -> Void = { _ in }
        var began: () -> Void = {}
        var ended: () -> Void = {}
        var submit: () -> Void = {}
        private var focusRequest: Int?
        private var pendingFocus = false

        func configure(custom: Bool, request: Int) {
            if (inputView != nil) != custom {
                inputView = custom ? emptyKeyboard : nil
                if isFirstResponder { reloadInputViews() }
            }
            if focusRequest != request {
                focusRequest = request
                pendingFocus = true
                focusIfNeeded()
            }
        }

        private func focusIfNeeded() {
            guard pendingFocus, window != nil else { return }
            pendingFocus = false
            becomeFirstResponder()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focusIfNeeded()
        }

        func send(_ input: GuestInputFrame) {
            switch input {
            case .key(.returnKey, _): submit()
            case .key(.escape, _): resignFirstResponder()
            default: localInput.apply(input, to: self)
            }
        }

        @objc func textChanged() { changed(text ?? "") }
        func textFieldDidBeginEditing(_ textField: UITextField) { began() }
        func textFieldDidEndEditing(_ textField: UITextField) { ended() }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool { submit(); return false }
    }

    func makeUIView(context: Context) -> Editor {
        let field = Editor()
        field.delegate = field
        field.placeholder = L(title)
        field.accessibilityIdentifier = identifier
        field.accessibilityLabel = L(title)
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.returnKeyType = returnKey
        field.keyboardType = returnKey == .go ? .webSearch : .default
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(field, action: #selector(Editor.textChanged), for: .editingChanged)
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: Editor, context: Context) -> CGSize? {
        // The browser overlay proposes the whole pane. A single-line editor only needs its font and touch target height.
        let intrinsic = field.intrinsicContentSize
        let width = proposal.width ?? max(0, intrinsic.width)
        return CGSize(width: width.isFinite ? width : UIView.layoutFittingExpandedSize.width,
                      height: max(44, ceil(intrinsic.height)))
    }

    func updateUIView(_ field: Editor, context: Context) {
        field.began = { [weak field] in
            keyboard.field = field
            DispatchQueue.main.async { [weak field] in
                if field?.isFirstResponder == true { requestKeyboard() }
            }
        }
        field.ended = { [weak field] in
            if keyboard.field === field {
                keyboard.field = nil
                keyboard.resetAccessoryModifiers()
            }
            endEditing()
        }
        field.submit = submit
        field.changed = { text = $0 }
        if field.markedTextRange == nil, field.text != text { field.text = text }
        field.configure(custom: usesJIKAKeyboard, request: focusRequest)
    }

    static func dismantleUIView(_ field: Editor, coordinator: ()) {
        field.delegate = nil
        field.began = {}
        field.ended = {}
        field.resignFirstResponder()
    }
}

struct BrowserKeyboardConfiguration {
    let usesJIKAKeyboard: Bool
    let requestKeyboard: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry var splitBrowserKeyboard: BrowserKeyboardConfiguration? = nil
}
