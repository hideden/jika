import SwiftUI
import UIKit

enum VoiceDraftKeyboardMode: String {
    case closed, system, custom
}

/// CSS points from the terminal's own closed row, including its camera and home indicator insets.
struct TerminalClosedRowLayout: Equatable {
    let keyHeight: CGFloat
    let gap: CGFloat
    let padding: EdgeInsets

    init?(_ values: [String: CGFloat]) {
        guard let height = values["keyHeight"], let gap = values["gap"],
              let left = values["left"], let right = values["right"],
              let top = values["top"], let bottom = values["bottom"],
              height > 0, [height, gap, left, right, top, bottom].allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        keyHeight = height
        self.gap = gap
        // The web deck has a one-point separator above the top padding.
        padding = EdgeInsets(top: top + 1, leading: left, bottom: bottom, trailing: right)
    }
}

/// The draft's custom keyboard can edit only the text view belonging to this presentation.
@MainActor
final class VoiceDraftKeyboardTarget: ObservableObject {
    weak var editor: VoiceDraftTextView?
    private let localInput = VoiceDraftLocalInput()
    private var held: [GuestInputFrame.Modifier] = []
    lazy var input = ScreenAccessoryInput { [weak self] frame in
        self?.apply(frame)
    }

    func commitComposition() {
        guard let editor, editor.mode != .closed else { return }
        editor.acceptMarkedText()
        editor.publishChanges()
    }

    func editingCommand(_ key: GuestInputFrame.Key) {
        // A system menu can temporarily take the first responder while it is open.
        guard let editor, editor.window != nil, !editor.isSubmitting else { return }
        localInput.apply(.key(key, modifiers: [.command]), to: editor)
        editor.publishChanges()
    }

    func paste(_ text: String) -> Bool {
        guard !text.isEmpty, let editor, editor.window != nil, !editor.isSubmitting else { return false }
        editor.acceptMarkedText()
        editor.insertText(text)
        editor.publishChanges()
        return true
    }

    func apply(_ frame: GuestInputFrame) {
        if case let .heldModifiers(modifiers) = frame {
            held = modifiers
            return
        }
        guard let editor, editor.window != nil, !editor.isSubmitting else { return }
        // The collapsed controls also edit this document. They must not summon
        // the system keyboard just to insert a space or move the selection.
        if editor.mode != .closed && !editor.isFirstResponder { editor.becomeFirstResponder() }
        if case let .key(key, modifiers) = frame {
            let active = GuestInputFrame.Modifier.allCases.filter { held.contains($0) || modifiers.contains($0) }
            localInput.apply(.key(key, modifiers: active), to: editor)
        } else {
            localInput.apply(frame, to: editor)
        }
        editor.publishChanges()
    }
}

@MainActor
struct VoiceDraftControlsRow: View {
    let scope: TerminalKeyboardPreferences.Scope
    let input: ScreenAccessoryInput
    let keyboardMode: VoiceDraftKeyboardMode
    var terminalLayout: TerminalClosedRowLayout?
    var paste: (String) -> Bool = { _ in false }
    let setKeyboard: (VoiceDraftKeyboardMode) -> Void
    let openDictation: () -> Void
    let showCommands: () -> Void

    // The terminal's fixed row has the same keys as the default screen row
    // except for Command-Return. Screen sharing uses the user's saved order.
    private static let terminalKeys = TerminalAccessoryLayout(scope: .screenClosed).visibleKeys
        .filter { $0.id != "commandEnter" }

    private var rowPadding: EdgeInsets {
        guard let terminalLayout else { return EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6) }
        let padding = terminalLayout.padding
        if keyboardMode == .closed { return padding }
        // The system accessory has six points around its keys and docks above the IME.
        // Keep a larger inset whenever the displayed row intersects a window occlusion.
        return EdgeInsets(top: 7, leading: max(6, padding.leading), bottom: max(6, padding.bottom),
                          trailing: max(6, padding.trailing))
    }

    var body: some View {
        let closedLayout = keyboardMode == .closed ? terminalLayout : nil
        ScreenClosedRow(input: input, keysOverride: scope == .terminal ? Self.terminalKeys : nil,
                        keyHeight: closedLayout?.keyHeight ?? 44, gap: closedLayout?.gap ?? 3,
                        showCommands: showCommands, identifierPrefix: scope.rawValue + ".dictation.controls",
                        hideSystemKeyboard: keyboardMode == .system ? { setKeyboard(.closed) } : nil,
                        paste: paste,
                        openCustom: { setKeyboard(.custom) }, openSystem: { setKeyboard(.system) },
                        openDictation: openDictation)
            .padding(rowPadding)
            .background(JIKAStyle.canvas)
            .overlay(alignment: .top) {
                if terminalLayout != nil {
                    Rectangle().fill(JIKAStyle.separator).frame(height: 1).allowsHitTesting(false)
                }
            }
    }
}

@MainActor
struct VoiceDraftTextField: UIViewRepresentable {
    @Binding var text: String
    let mode: VoiceDraftKeyboardMode
    let target: VoiceDraftKeyboardTarget
    let identifier: String
    let userChangedMode: (VoiceDraftKeyboardMode) -> Void
    let movePanel: (CGSize) -> Void

    func makeUIView(context: Context) -> VoiceDraftTextView {
        let view = VoiceDraftTextView()
        view.delegate = view
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .callout)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 2, left: 5, bottom: 2, right: 5)
        view.textContainer.lineFragmentPadding = 0
        view.textColor = .label
        view.accessibilityLabel = L("keyboard.dictation")
        view.accessibilityHint = L("dictation.draft.move.hint")
        view.accessibilityCustomActions = [
            (L("dictation.draft.move.left"), CGSize(width: -32, height: 0)),
            (L("dictation.draft.move.right"), CGSize(width: 32, height: 0)),
            (L("dictation.draft.move.up"), CGSize(width: 0, height: -32)),
            (L("dictation.draft.move.down"), CGSize(width: 0, height: 32))
        ].map { name, offset in
            UIAccessibilityCustomAction(name: name) { [weak view] _ in
                guard let view else { return false }
                view.movePanel(offset)
                return true
            }
        }
        view.accessibilityIdentifier = identifier
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.inputAssistantItem.leadingBarButtonGroups = []
        view.inputAssistantItem.trailingBarButtonGroups = []
        view.enablePanelMovement()
        target.editor = view
        return view
    }

    func updateUIView(_ view: VoiceDraftTextView, context: Context) {
        view.textChanged = { text = $0 }
        view.modeChanged = userChangedMode
        view.movePanel = movePanel
        view.updateTranscription(text)
        view.show(mode)
    }

    static func dismantleUIView(_ view: VoiceDraftTextView, coordinator: ()) {
        view.delegate = nil
        view.textChanged = { _ in }
        view.modeChanged = { _ in }
        view.movePanel = { _ in }
        view.show(.closed)
    }
}

private final class VoiceDraftMoveGesture: UILongPressGestureRecognizer {
    private(set) var touchDownPoint: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touchDownPoint == nil, let window = view?.window {
            touchDownPoint = touches.first?.location(in: window)
        }
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        touchDownPoint = nil
    }

    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
        // Give a stationary hold priority over selection, loupe and dragging.
        // A tap (or an immediate swipe to scroll the field) still goes to UIKit.
        if let view, let otherView = other.view, otherView === view || otherView.isDescendant(of: view) {
            return true
        }
        return super.shouldBeRequiredToFail(by: other)
    }
}

@MainActor
final class VoiceDraftTextView: UITextView, UITextViewDelegate {
    private let silentInputView = UIView(frame: .zero)
    private(set) var mode = VoiceDraftKeyboardMode.closed
    var textChanged: (String) -> Void = { _ in }
    var modeChanged: (VoiceDraftKeyboardMode) -> Void = { _ in }
    var movePanel: (CGSize) -> Void = { _ in }
    private var previousDragPoint: CGPoint?
    private var switchingKeyboard = false
    var isSubmitting = false

    func enablePanelMovement() {
        let press = VoiceDraftMoveGesture(target: self, action: #selector(dragPanel(_:)))
        press.minimumPressDuration = 0.3
        press.delaysTouchesBegan = true
        addGestureRecognizer(press)
    }

    @objc func dragPanel(_ press: UILongPressGestureRecognizer) {
        guard let window else { previousDragPoint = nil; return }
        // The field itself travels with the finger. Window coordinates keep the
        // displacement independent of SwiftUI repositioning the panel.
        let point = press.location(in: window)
        switch press.state {
        case .began:
            // Text interaction can defer recognition until the finger has
            // already moved. Keep the original grip point under the finger.
            previousDragPoint = (press as? VoiceDraftMoveGesture)?.touchDownPoint ?? point
            fallthrough
        case .changed, .ended:
            if let previousDragPoint, point != previousDragPoint {
                movePanel(CGSize(width: point.x - previousDragPoint.x, height: point.y - previousDragPoint.y))
            }
            previousDragPoint = press.state == .ended ? nil : point
        default:
            previousDragPoint = nil
        }
    }

    func updateTranscription(_ transcript: String) {
        // UIKit owns the draft while typing. An IME may already have cleared
        // markedTextRange when a layout update reads the older SwiftUI value.
        guard mode == .closed, !isFirstResponder, text != transcript else { return }
        text = transcript
        selectedTextRange = textRange(from: endOfDocument, to: endOfDocument)
        scrollRangeToVisible(selectedRange)
    }

    func show(_ requested: VoiceDraftKeyboardMode) {
        guard requested != mode else { return }
        switchingKeyboard = true
        defer { switchingKeyboard = false }
        acceptMarkedText()
        let selection = selectedTextRange == nil ? nil : selectedRange
        mode = requested
        // UIKit may retain the previous zero-height keyboard on a reload.
        // End the old input session when switching to the system keyboard.
        if isFirstResponder && requested != .custom { resignFirstResponder() }
        inputView = requested == .custom ? silentInputView : nil
        guard requested != .closed, window != nil else { return }
        if isFirstResponder { reloadInputViews() } else { becomeFirstResponder() }
        if let selection {
            selectedRange = selection
        } else if selectedTextRange == nil {
            selectedTextRange = textRange(from: endOfDocument, to: endOfDocument)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && mode != .closed && !isFirstResponder { becomeFirstResponder() }
    }

    func publishChanges() { textChanged(text) }
    func textViewDidChange(_ textView: UITextView) { publishChanges() }
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        !isSubmitting
    }

    func acceptMarkedText() {
        guard let marked = markedTextRange else { return }
        if let visibleCandidate = text(in: marked), !visibleCandidate.isEmpty {
            insertText(visibleCandidate)
        } else {
            unmarkText()
        }
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        guard !switchingKeyboard, mode == .closed else { return }
        mode = .system
        modeChanged(.system)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        // Interaction with the inline keyboard's web view can borrow focus.
        // Its explicit Hide/System actions decide when to leave custom mode.
        guard !switchingKeyboard, mode == .system else { return }
        mode = .closed
        inputView = nil
        modeChanged(.closed)
    }
}

@MainActor
struct VoiceDraftInlineKeyboard: UIViewRepresentable {
    @Environment(\.activeKeyboardLayout) private var layout
    let target: VoiceDraftKeyboardTarget
    let scope: TerminalKeyboardPreferences.Scope
    let maximumHeight: CGFloat
    let identifier: String
    let showSystem: () -> Void
    let hide: () -> Void
    let showCommands: () -> Void
    let heightChanged: (CGFloat) -> Void

    func makeUIView(context: Context) -> ScreenRepeatKeyboard {
        let keyboard = ScreenRepeatKeyboard(scope: scope, send: target.input.send)
        keyboard.accessibilityIdentifier = identifier
        keyboard.acceptsInput = { [weak target] in
            guard let editor = target?.editor else { return false }
            return editor.mode == .custom && editor.window != nil && !editor.isSubmitting
        }
        return keyboard
    }

    func updateUIView(_ view: ScreenRepeatKeyboard, context: Context) {
        view.maximumLayoutHeight = maximumHeight
        view.heightChanged = heightChanged
        view.showLocalEditingCommands = showCommands
        view.updateControls(input: target.input, showSystemKeyboard: showSystem, hideKeyboard: hide)
        view.setKeyboardDefinition(layout.definition, target: "browser")
        view.resume()
    }

    static func dismantleUIView(_ view: ScreenRepeatKeyboard, coordinator: ()) {
        view.acceptsInput = { false }
        view.heightChanged = { _ in }
        view.showLocalEditingCommands = nil
        view.cancelRepeating()
        view.updateControls(input: nil, showSystemKeyboard: {}, hideKeyboard: {})
    }
}
