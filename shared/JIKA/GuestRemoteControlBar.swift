import SwiftUI

#if os(iOS)
@MainActor
struct GuestRemoteControlBar: View {
    let controlEnabled: Bool
    let hasControlGrant: Bool
    @ObservedObject var input: ScreenAccessoryInput
    let menuPresented: Bool
    var supportsDefinitionInput = false
    var supportsDirectThreeFingerSwipes: () -> Bool = { false }
    var draftPresented = false
    var inputGrant: UUID?
    var isCurrentGrant: (UUID) -> Bool = { _ in false }
    let openDictation: (_ openWithSystemKeyboard: Bool) -> Bool
    var openPassword: () -> Bool = { false }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.activeKeyboardLayout) private var layout
    @State private(set) var keyboardRequest: UUID?
    @State private var systemKeyboardIsPresented = false
    @State private var inlineBridge = ScreenInlineKeyboardBridge()
    @State private var inlineHeight = ScreenRepeatKeyboard.initialHeight
    @State private var renderedKeys = false
    @AppStorage("screen.keyboard.prefersLetterRepeat") private var prefersLetterRepeat = true
    @ObservedObject private var closedRow = TerminalAccessoryPreferences.screenClosed

    private var showsSoftwareKeyboard: Bool { keyboardRequest != nil }
    private var inputEnabled: Bool { controlEnabled && !menuPresented && !draftPresented && scenePhase == .active }
    private var showCustomPanel: Bool { showsSoftwareKeyboard && prefersLetterRepeat && inputEnabled }
    private var keyboardVisible: Bool { showCustomPanel || (showsSoftwareKeyboard && !prefersLetterRepeat && systemKeyboardIsPresented) }

    private func openKeyboard(custom: Bool) {
        input.dismissCommands()
        prefersLetterRepeat = custom
        keyboardRequest = UUID()
    }

    private func beginEditor(_ open: () -> Bool) {
        // Stop the remote responder before the local field can accept input.
        guard inputEnabled, open() else { return }
        inlineBridge.responder?.configure(enabled: false, softwareKeyboardVisible: false)
        input.releaseAll()
    }

    private func paste(_ text: String) -> Bool {
        guard inputEnabled, let grant = inputGrant, let responder = inlineBridge.responder else { return false }
        return responder.pasteText(text, releaseModifiers: input.releaseAll, isCurrent: { isCurrentGrant(grant) })
    }

    private func sendAccessoryInput(_ action: @escaping () -> Void) {
        inlineBridge.responder?.afterPendingAccessoryInput {
            if let grant = inputGrant, !isCurrentGrant(grant) { return }
            action()
        }
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // The responder handles system text and hardware keys in every presentation.
            ScreenKeyboardInput(softwareKeyboardVisible: showsSoftwareKeyboard,
                                presentationRequest: keyboardRequest,
                                prefersLetterRepeat: prefersLetterRepeat,
                                isEnabled: inputEnabled, send: input.send,
                                supportsDirectThreeFingerSwipes: supportsDirectThreeFingerSwipes,
                                onKeyboardVisibilityChange: { systemKeyboardIsPresented = $0 },
                                onSoftwareKeyboardDismissed: { keyboardRequest = nil },
                                inlineKeyboard: inlineBridge)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if showCustomPanel {
                ScreenInlineKeyboard(input: input, bridge: inlineBridge,
                                     showSystemKeyboard: { input.dismissCommands(); prefersLetterRepeat = false },
                                     hideKeyboard: { input.dismissCommands(); keyboardRequest = nil },
                                     updateHeight: { inlineHeight = $0 },
                                     showRenderedKeys: { renderedKeys = $0 },
                                     definition: layout.definition, supportsDefinitionInput: supportsDefinitionInput)
                    .frame(maxWidth: .infinity)
                    .frame(height: inlineHeight)
                    .overlay {
                        if !renderedKeys {
                            VStack(spacing: 0) {
                                ProgressView()
                                    .tint(JIKAStyle.accent)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                accessoryRow
                            }
                            .background(JIKAStyle.canvas)
                        }
                    }
                    .onDisappear { renderedKeys = false }
            } else if !draftPresented {
                accessoryRow
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: inputEnabled) { _, enabled in
            // The menu can change while UIKit keeps the focused text view mounted
            // without another representable update. Apply input permission to that view immediately.
            inlineBridge.responder?.configure(enabled: enabled, softwareKeyboardVisible: showsSoftwareKeyboard,
                                              prefersLetterRepeat: prefersLetterRepeat, presentationRequest: keyboardRequest)
        }
        .onChange(of: controlEnabled) { _, enabled in
            if !enabled { keyboardRequest = nil }
        }
    }

    private var accessoryRow: some View {
        HStack(spacing: 3) {
            if controlEnabled && !showsSoftwareKeyboard {
                ScreenClosedRow(input: input, paste: paste, sendInput: sendAccessoryInput, openCustom: { openKeyboard(custom: true) },
                                openSystem: { openKeyboard(custom: false) }, openDictation: { beginEditor { openDictation(false) } },
                                openPassword: { beginEditor(openPassword) })
            } else if controlEnabled {
                // The same key width and gap as the closed row, so opening a keyboard keeps the keys' size.
                GeometryReader { geometry in
                    let unit = ScreenClosedRow.keyWidth(in: geometry.size.width, keyCount: closedRow.layout.visibleKeys.count)
                    HStack(spacing: ScreenClosedRow.gap) {
                        Button {
                            input.dismissCommands()
                            keyboardRequest = keyboardVisible ? nil : UUID()
                        } label: {
                            keyboardControlIcon(keyboardVisible ? ScreenKeyboardIcon.hide : ScreenKeyboardIcon.system, width: unit)
                        }
                        .buttonStyle(ScreenKeyStyle(isKeyboardControl: true))
                        .accessibilityLabel(keyboardVisible ? L("screen.keyboard.hide") : L("screen.keyboard.show"))
                        .accessibilityIdentifier("screen.controls.keyboard")

                        Button {
                            input.dismissCommands()
                            prefersLetterRepeat.toggle()
                        } label: {
                            keyboardControlIcon(prefersLetterRepeat ? ScreenKeyboardIcon.system : ScreenKeyboardIcon.custom, width: unit)
                        }
                        .buttonStyle(ScreenKeyStyle(isKeyboardControl: true))
                        .accessibilityLabel(prefersLetterRepeat ? L("screen.keyboard.system.switch") : L("screen.keyboard.repeat.switch"))
                        .accessibilityIdentifier("screen.controls.letterRepeat")

                        if !prefersLetterRepeat {
                            ScreenDictationKey(width: unit, id: "screen.controls.openDictation",
                                              action: { beginEditor { openDictation(true) } }, openPassword: { beginEditor(openPassword) })
                            RemotePasteKey(width: unit, id: "screen.controls.paste", send: paste)
                        }

                        ScrollView(.horizontal) {
                            HStack(spacing: ScreenClosedRow.gap) {
                                modifier(.command, "⌘", "Command", width: unit)
                                modifier(.shift, "⇧", "Shift", width: unit)
                                modifier(.option, "⌥", "Option", width: unit)
                                modifier(.control, "⌃", "Control", width: unit)
                                key("Esc", L("keyboard.escape"), .escape, width: unit)
                                key("Tab", L("keyboard.tab"), .tab, width: unit)
                                key("←", L("keyboard.left"), .leftArrow, width: unit)
                                key("↓", L("keyboard.down"), .downArrow, width: unit)
                                key("↑", L("keyboard.up"), .upArrow, width: unit)
                                key("→", L("keyboard.right"), .rightArrow, width: unit)
                            }
                        }
                        .scrollIndicators(.hidden)
                        .frame(maxWidth: .infinity)
                        if !keyboardVisible {
                            key("⏎", L("keyboard.return"), .returnKey, width: unit)
                        }
                    }
                }
                .frame(height: 44)
            } else {
                Text(hasControlGrant ? L("control.permission.active") : L("control.view.only"))
                    .font(.caption)
                    .foregroundStyle(JIKAStyle.muted)
                    .padding(.leading, 8)
                Spacer()
            }
        }
        .disabled(!inputEnabled)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(JIKAStyle.canvas)
        .overlay(alignment: .top) {
            Rectangle().fill(JIKAStyle.separator).frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    private func modifier(_ modifier: GuestInputFrame.Modifier, _ symbol: String, _ label: String, width: CGFloat) -> some View {
        let state = input.state(of: modifier)
        return ScreenModifierKey(symbol: symbol, label: label, id: "screen.controls.modifier." + modifier.rawValue, width: width,
                                 state: state, tap: { count in sendAccessoryInput { input.tap(modifier, count: count) } })
    }

    private func keyboardControlIcon(_ image: UIImage, width: CGFloat) -> some View {
        Image(uiImage: image).renderingMode(.template)
            .resizable().scaledToFit()
            .frame(width: min(22, width), height: 21)
            .frame(width: width)
    }

    private func key(_ title: String, _ label: String, _ key: GuestInputFrame.Key, width: CGFloat) -> some View {
        Button { sendAccessoryInput { input.send(.key(key, modifiers: [])) } } label: {
            Text(verbatim: title)
                .font(ScreenKeyStyle.legendFont(title, width: width))
                .lineLimit(1).minimumScaleFactor(0.5)
                .padding(.horizontal, 2)
                .frame(width: width)
        }
        .buttonStyle(ScreenKeyStyle())
        .buttonRepeatBehavior(key == .returnKey ? .disabled : .enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier("screen.controls.key." + key.rawValue)
    }
}

@MainActor
struct ScreenClosedRow: View {
    @ObservedObject var input: ScreenAccessoryInput
    @ObservedObject var preferences: TerminalAccessoryPreferences = .screenClosed
    var keysOverride: [TerminalAccessoryLayout.Key]? = nil
    var keyHeight: CGFloat = 44
    var gap: CGFloat = Self.gap
    var showCommands: (() -> Void)? = nil
    var identifierPrefix = "screen.controls"
    var hideSystemKeyboard: (() -> Void)? = nil
    var paste: (String) -> Bool = { _ in false }
    var sendInput: (@escaping () -> Void) -> Void = { $0() }
    let openCustom: () -> Void
    let openSystem: () -> Void
    let openDictation: () -> Void
    var openPassword: (() -> Void)? = nil

    static let gap: CGFloat = 3

    /// Up to 13 keys always fit, including the two keyboard switches. When more are enabled, the
    /// switches stay anchored and the overflow scrolls on narrow screens.
    static func keyWidth(in width: CGFloat, keyCount: Int, gap: CGFloat = Self.gap) -> CGFloat {
        let capacity = max(13, Int((width + gap) / (44 + gap)))
        let slots = min(capacity, keyCount + 2)
        return max(0, (width - CGFloat(slots - 1) * gap) / CGFloat(slots))
    }

    var body: some View {
        GeometryReader { geometry in
            let keys = keysOverride ?? preferences.layout.visibleKeys
            let count = keys.count + 2
            let capacity = max(13, Int((geometry.size.width + gap) / (44 + gap)))
            let width = Self.keyWidth(in: geometry.size.width, keyCount: keys.count, gap: gap)
            HStack(spacing: gap) {
                if let hideSystemKeyboard {
                    keyboardSwitch(ScreenKeyboardIcon.hide, label: L("keyboard.hide"),
                                   id: identifierPrefix + ".hideKeyboard", width: width, open: hideSystemKeyboard)
                }
                keyboardSwitch(ScreenKeyboardIcon.custom, label: L("keyboard.custom.open"),
                               id: identifierPrefix + ".keyboard", width: width, open: openCustom)
                if hideSystemKeyboard == nil {
                    keyboardSwitch(ScreenKeyboardIcon.system, label: L("keyboard.system.open"),
                                   id: identifierPrefix + ".systemKeyboard", width: width, open: openSystem)
                }
                if count > capacity {
                    ScrollView(.horizontal) {
                        HStack(spacing: gap) { editableKeys(keys, width: width) }
                    }
                    .scrollIndicators(.hidden)
                } else {
                    editableKeys(keys, width: width)
                }
            }
        }
        .frame(height: keyHeight)
    }

    private func keyboardSwitch(_ image: UIImage, label: String, id: String, width: CGFloat,
                                open: @escaping () -> Void) -> some View {
        Button(action: open) {
            Image(uiImage: image).renderingMode(.template)
                .resizable().scaledToFit().frame(width: min(22, width), height: 21)
                .frame(width: width)
        }
        .buttonStyle(ScreenKeyStyle(isKeyboardControl: true, height: keyHeight))
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func editableKeys(_ keys: [TerminalAccessoryLayout.Key], width: CGFloat) -> some View {
        ForEach(keys) { key in
            if let action = ScreenClosedRowAction(id: key.id) {
                let label = key.accessibilityLabel ?? key.label
                let id = (identifierPrefix == "screen.controls" ? "screen.closed" : identifierPrefix) + "." + key.id
                let tap = { (count: Int) in
                    if case .shortcuts = action, let showCommands { showCommands() }
                    else { sendInput { action.perform(with: input, tapCount: count, openDictation: openDictation) } }
                }
                if case .dictation = action {
                    ScreenDictationKey(width: width, height: keyHeight, id: id, action: openDictation, openPassword: openPassword)
                } else if case .paste = action {
                    RemotePasteKey(width: width, height: keyHeight, id: id, send: paste)
                } else if case let .modifier(modifier) = action {
                    ScreenModifierKey(symbol: key.label, label: label, id: id, width: width, height: keyHeight,
                                      state: input.state(of: modifier), tap: tap)
                } else {
                    Button { tap(1) } label: {
                        Text(verbatim: key.label)
                            .font(ScreenKeyStyle.legendFont(key.label, width: width))
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .padding(.horizontal, 2).frame(width: width)
                    }
                    .buttonStyle(ScreenKeyStyle(height: keyHeight))
                    .buttonRepeatBehavior(action.repeats ? .enabled : .disabled)
                    .accessibilityLabel(label)
                    .accessibilityIdentifier(id)
                }
            }
        }
    }
}

private struct ScreenDictationKey: View {
    let width: CGFloat
    var height: CGFloat = 44
    let id: String
    let action: () -> Void
    let openPassword: (() -> Void)?
    @State private var pressed = false

    var body: some View {
        ScreenKeyStyle(isKeyboardControl: true, height: height).surface(
            ScreenKeyStyle.accessoryIcon(Image(.dictationDraftIcon), width: width),
            pressed: pressed
        )
        .overlay(alignment: .bottomLeading) {
            if openPassword != nil {
                Image(systemName: "character.textbox").resizable().scaledToFit()
                    .foregroundStyle(JIKAStyle.keyboardControlInk.opacity(0.8))
                    .frame(width: min(11, width * 0.28), height: 10)
                    .padding(.leading, 3).padding(.bottom, 2)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
        .overlay {
            ScreenKeyHitTarget(label: L("keyboard.dictation"), id: id, openPassword: openPassword,
                               tap: { _ in action() }, highlight: { pressed = $0 })
        }
    }
}

/// UIKit supplies the tap count even when a ScrollView delays control events.
/// A single tap takes effect immediately, before a second key or a click can arrive.
private struct ScreenModifierKey: View {
    let symbol: String
    let label: String
    let id: String
    var width: CGFloat = 44
    var height: CGFloat = 44
    let state: ScreenAccessoryInput.Mode
    let tap: (Int) -> Void
    @State private var pressed = false

    var body: some View {
        ScreenKeyStyle(selected: state != .off, locked: state == .locked, height: height).surface(
            Text(verbatim: symbol).font(ScreenKeyStyle.legendFont(symbol, width: width))
                .lineLimit(1).minimumScaleFactor(0.5).frame(width: width),
            pressed: pressed
        )
        .accessibilityHidden(true)
        .overlay {
            ScreenKeyHitTarget(label: label, id: id, value: state == .locked ? L("keyboard.modifier.locked") : state == .once ? L("keyboard.modifier.next.only") : L("setting.off"),
                               tap: tap, highlight: { pressed = $0 })
        }
    }
}

private struct ScreenKeyHitTarget: UIViewRepresentable {
    let label: String
    let id: String
    var value: String? = nil
    var openPassword: (() -> Void)? = nil
    let tap: (Int) -> Void
    let highlight: (Bool) -> Void

    final class Control: UIButton {
        var tap: (Int) -> Void = { _ in }
        var highlight: (Bool) -> Void = { _ in }
        var openPassword: (() -> Void)?
        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { activatePassword() }
        }
        @discardableResult @objc func activatePassword() -> Bool {
            guard isEnabled, let openPassword else { return false }
            openPassword()
            return true
        }
        override var isHighlighted: Bool {
            didSet { if oldValue != isHighlighted { highlight(isHighlighted) } }
        }
        @objc func activate(_ sender: UIButton, event: UIEvent?) {
            tap(event?.touches(for: self)?.first?.tapCount ?? 1)
        }
        override func accessibilityActivate() -> Bool {
            guard isEnabled else { return false }
            tap(1)
            return true
        }
        @objc func lock() -> Bool {
            tap(2)
            return true
        }
    }

    func makeUIView(context: Context) -> Control {
        let view = Control(frame: .zero)
        view.addTarget(view, action: #selector(Control.activate(_:event:)), for: .touchUpInside)
        if openPassword != nil {
            let hold = UILongPressGestureRecognizer(target: view, action: #selector(Control.held(_:)))
            hold.minimumPressDuration = 0.45
            view.addGestureRecognizer(hold)
            view.accessibilityHint = L("keyboard.password.input.hold")
            view.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: L("keyboard.password.input"), target: view,
                                            selector: #selector(Control.activatePassword))
            ]
        } else if value != nil {
            view.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: L("keyboard.modifier.lock"), target: view, selector: #selector(Control.lock))
            ]
        }
        return view
    }

    func updateUIView(_ view: Control, context: Context) {
        view.isEnabled = context.environment.isEnabled
        view.tap = tap
        view.openPassword = openPassword
        view.highlight = highlight
        view.accessibilityLabel = label
        view.accessibilityIdentifier = id
        view.accessibilityValue = value
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Control, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

struct ScreenViewerSettings: View {
    let receivedSize: CGSize?
    var directSwipeFingerCounts: Set<Int>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScreenQualityPicker(direction: .receive)
            if let receivedSize {
                Text(verbatim: L(.screenVideoReceivedSize(Int(receivedSize.width), Int(receivedSize.height))))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            ScreenCursorPicker()
            ScreenSwipeModePicker(directSwipeFingerCounts: directSwipeFingerCounts)
        }
        .padding(16)
    }
}

struct ScreenKeyStyle: ButtonStyle {
    var selected = false
    var locked = false
    var isKeyboardControl = false
    var height: CGFloat = 44

    // Match the system face, CSS weight 450 and label-width scaling of terminal-keyboard-layout.css.
    static func legendFont(_ label: String, width: CGFloat = 44) -> Font {
        let size = min(22, max(1, width - 4) * 1.55 / CGFloat(max(label.count, 1)))
        let weight = UIFont.Weight(rawValue: (UIFont.Weight.regular.rawValue + UIFont.Weight.medium.rawValue) / 2)
        return Font(UIFont.systemFont(ofSize: size, weight: weight))
    }

    func makeBody(configuration: Configuration) -> some View {
        surface(configuration.label, pressed: configuration.isPressed)
    }

    static func accessoryIcon(_ image: Image, width: CGFloat) -> some View {
        image.renderingMode(.template).resizable().scaledToFit()
            .frame(width: min(width, 21), height: 20).frame(width: width)
    }

    func surface<Label: View>(_ label: Label, pressed: Bool) -> some View {
        let ink = isKeyboardControl ? JIKAStyle.keyboardControlInk : JIKAStyle.ink
        let fill = isKeyboardControl ? JIKAStyle.keyboardControlFill : JIKAStyle.specialKeyFill
        return label
            .foregroundStyle(selected ? JIKAStyle.latchedKeyInk : ink)
            .frame(height: height)
            .background(selected ? JIKAStyle.latchedKeyFill : pressed ? JIKAStyle.accentSoft : fill,
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? JIKAStyle.accent : JIKAStyle.separator, lineWidth: 0.75)
            }
            .overlay(alignment: .bottom) {
                if locked {
                    Capsule().fill(JIKAStyle.latchedKeyInk)
                        .frame(width: 14, height: 2).padding(.bottom, 6)
                }
            }
            .contentShape(Rectangle())
    }
}
#else
@MainActor
private struct MacViewerMicrophoneToggle: View {
    @ObservedObject var screen: GuestConnectionModel
    @ObservedObject var microphone: ScreenMicrophoneSession

    var body: some View {
        let enabled = microphone.state != .off
        Toggle(isOn: Binding(get: { enabled }, set: { microphone.setEnabled($0) })) {
            Label("screen.microphone.send", systemImage: enabled ? "mic.fill" : "mic.slash")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .tint(JIKAStyle.warning)
        .disabled(!enabled && !screen.canRequestScreenAudio)
        .help(enabled ? L("screen.microphone.stop") : L("screen.microphone.send"))
        .accessibilityIdentifier("screen.microphone.toggle")
    }
}

@MainActor
private struct MacViewerMicrophoneStatus: View {
    @ObservedObject var microphone: ScreenMicrophoneSession

    var body: some View {
        if microphone.state != .off {
            HStack(spacing: 10) {
                Label(microphone.state == .active ? L("screen.microphone.sending") : L("screen.microphone.preparing"),
                      systemImage: "mic.fill")
                    .foregroundStyle(JIKAStyle.warning)
                Button("screen.microphone.stop", action: microphone.stop)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("screen.microphone.live.stop")
            }
            .font(.callout)
        } else if let message = microphone.message {
            Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
struct GuestRemoteControlBar: View {
    @ObservedObject var screen: GuestConnectionModel
    var onReturn: (() -> Void)? = nil
    @Binding var sendShortcuts: Bool
    @Binding var threeFingerSwipesEnabled: Bool
    let captureStatus: MacScreenCaptureStatus
    var directSwipesUnavailable = false
    private var allowsInput: Bool {
        screen.draftInputGrant != nil
    }
    @State private var isEnteringText = false
    @State private var draft = ""
    @FocusState private var textFocused: Bool

    private var isValidText: Bool { GuestInputFrame.text(draft).isValid }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    connectionInfo
                    Spacer(minLength: 0)
                    toolbarControls
                    audioControls
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        connectionInfo
                        Spacer(minLength: 0)
                        audioControls
                    }
                    ViewThatFits(in: .horizontal) {
                        toolbarControls
                        toolbarControls.controlSize(.small)
                    }
                }
            }
            .font(.callout)
            .buttonStyle(.bordered)
            if let message = screen.clipboardMessage {
                Text(verbatim: message).font(.caption).foregroundStyle(.secondary)
            }
            if allowsInput && directSwipesUnavailable {
                Text("screen.trackpad.direct.unavailable.mac")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if allowsInput && sendShortcuts && (captureStatus == .appEventsOnly || !GuestScreenInput.isTrusted) {
                Button("screen.capture.access") {
                    GuestScreenInput.requestAccessibility()
                    NSWorkspace.shared.open(ReceiverPermissionIssue.accessibility.settingsURL)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            MacViewerMicrophoneStatus(microphone: screen.microphone)
            if let message = screen.screenAudioMessage {
                Text(verbatim: message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if isEnteringText && allowsInput {
                HStack {
                    TextField("control.text.to.send", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($textFocused)
                        .onAppear { textFocused = true }
                        .onSubmit(sendText)
                    Button("action.send", action: sendText)
                        .buttonStyle(JIKAPrimaryButtonStyle())
                        .disabled(!isValidText)
                }
                if !draft.isEmpty && !isValidText {
                    Text(.controlTextByteLimit(GuestInputFrame.maximumTextBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(JIKAStyle.surface)
        .environment(\.colorScheme, .dark)
        .onChange(of: allowsInput) { _, enabled in
            if !enabled { isEnteringText = false; draft = ""; textFocused = false }
        }
        .onDisappear { textFocused = false }
    }

    @ViewBuilder
    private var connectionInfo: some View {
        if let onReturn {
            Button(action: onReturn) { Image(systemName: "chevron.backward") }
                .accessibilityLabel("terminal.connection.back").keyboardShortcut(.cancelAction)
        }
        Text(verbatim: screen.peerDisplayName ?? L("screen.sharing.title"))
            .font(.headline).lineLimit(1)
        HStack(spacing: 5) {
            Circle().fill(screen.canSendRemoteControl ? JIKAStyle.accent : JIKAStyle.muted)
                .frame(width: 6, height: 6)
            Text(screen.canSendRemoteControl ? L("control.allow") : L("control.view.only"))
        }
        .fixedSize()
        .font(.caption.weight(.medium)).foregroundStyle(JIKAStyle.muted)
    }

    private var toolbarControls: some View {
        HStack(spacing: 6) {
            if let grant = screen.draftInputGrant { inputControls(grant: grant) }
            ScreenQualityPicker(compact: true, screen: screen)
                .labelStyle(.iconOnly)
                .help("screen.quality.receive")
            clipboardToggle
        }
        .fixedSize()
    }

    private var audioControls: some View {
        HStack(spacing: 6) {
            MacViewerMicrophoneToggle(screen: screen, microphone: screen.microphone)
            ScreenAudioToggle(screen: screen)
        }
        .fixedSize()
    }

    private var clipboardToggle: some View {
        Toggle(isOn: Binding(get: { screen.clipboardEnabled }, set: { screen.setClipboardEnabled($0) })) {
            ScreenToolbarIcon(symbol: .clipboardSync, enabled: screen.clipboardEnabled)
        }
        .toggleStyle(.button)
        .accessibilityLabel(Text("screen.clipboard.sync"))
        .disabled(!screen.canSyncClipboard && !screen.clipboardEnabled)
        .help(screen.canSyncClipboard ? L("screen.clipboard.hint") : L("screen.clipboard.requires.control"))
        .accessibilityIdentifier("screen.clipboard.toggle")
    }

    @ViewBuilder
    private func inputControls(grant: UUID) -> some View {
        ForEach([ScreenSystemAction.missionControl, .previousDesktop, .nextDesktop], id: \.self) { action in
            Button {
                send(.systemAction(action), grant: grant)
            } label: {
                DesktopActionIcon(action: action)
            }
            .help(action.title)
            .accessibilityLabel(Text(verbatim: action.title))
            .accessibilityIdentifier("screen.controls.command." + action.rawValue)
        }
        shortcutMenu(grant: grant)
        Toggle(isOn: $sendShortcuts) {
            ScreenToolbarIcon(symbol: .shortcuts, enabled: sendShortcuts)
        }
        .toggleStyle(.button)
        .help(sendShortcuts ? L("screen.capture.disable") : L("screen.capture.enable"))
        .accessibilityLabel(Text("screen.capture.title"))
        .accessibilityHint(Text("screen.capture.description"))
        .accessibilityIdentifier("screen.controls.capture")
        Toggle(isOn: $threeFingerSwipesEnabled) {
            ScreenToolbarIcon(symbol: .threeFingerSwipe, enabled: threeFingerSwipesEnabled)
        }
        .toggleStyle(.button)
        .accessibilityLabel(Text("screen.trackpad.three.finger.swipes"))
        .accessibilityIdentifier("screen.controls.threeFingerSwipes")
        .help("screen.trackpad.three.finger.swipes")
        Button {
            isEnteringText.toggle()
            if !isEnteringText { textFocused = false }
        } label: {
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(lineWidth: 1.4)
                .frame(width: 26, height: 13)
                .overlay(alignment: .leading) {
                    HStack(spacing: 1.5) {
                        Text(verbatim: "Aa").font(.system(size: 8, weight: .medium))
                        Rectangle().frame(width: 1, height: 8)
                    }
                    .padding(.leading, 3.5)
                }
        }
        .accessibilityLabel(isEnteringText ? L("control.text.close") : L("control.text.enter"))
        .help(isEnteringText ? L("control.text.close") : L("control.text.enter"))
        .accessibilityIdentifier("guest.control.text")
    }

    private func shortcutMenu(grant: UUID) -> some View {
        Menu {
            shortcutButtons(ScreenCommand.navigation, grant: grant)
            Divider()
            shortcutButtons(ScreenCommand.editing, grant: grant)
            Divider()
            shortcutButtons(ScreenCommand.windowAndApp, grant: grant)
        } label: {
            Text(verbatim: "⌘+")
                .font(.system(size: 13, weight: .semibold))
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("screen.shortcut.send.from.menu")
        .accessibilityLabel("screen.shortcut.send.from.menu")
        .accessibilityIdentifier("screen.controls.shortcuts")
    }

    private func shortcutButtons(_ commands: [ScreenCommand], grant: UUID) -> some View {
        ForEach(commands) { command in
            Button {
                send(command.frame, grant: grant)
            } label: {
                Text(verbatim: command.chord.map { "\(command.title)  \($0)" } ?? command.title)
            }
        }
    }

    private func send(_ frame: GuestInputFrame, grant: UUID) {
        guard screen.draftInputGrant == grant else { return }
        screen.enqueueRemoteControl(frame)
    }

    private func sendText() {
        guard allowsInput && isValidText else { return }
        screen.enqueueRemoteControl(.text(draft))
        draft = ""
        textFocused = true
    }
}

private struct DesktopActionIcon: View {
    let action: ScreenSystemAction

    var body: some View {
        Group {
            switch action {
            case .missionControl:
                Path { path in
                    for rect in [CGRect(x: 1, y: 1, width: 11, height: 7),
                                 CGRect(x: 14.5, y: 2, width: 5.5, height: 5),
                                 CGRect(x: 3, y: 10.5, width: 6, height: 4.5),
                                 CGRect(x: 11.5, y: 10, width: 9, height: 6)] {
                        path.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                    }
                }
                .stroke(lineWidth: 1.4)
            case .previousDesktop, .nextDesktop:
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(lineWidth: 1.4)
                    .frame(width: 20, height: 14)
                    .overlay {
                        Image(systemName: action == .previousDesktop ? "arrow.left" : "arrow.right")
                            .font(.system(size: 9, weight: .bold))
                    }
            }
        }
        .frame(width: 22, height: 17)
    }
}

private struct ScreenToolbarIcon: View {
    enum Symbol {
        case shortcuts, threeFingerSwipe, clipboardSync

        var width: CGFloat {
            switch self {
            case .shortcuts: 40
            case .threeFingerSwipe: 22
            case .clipboardSync: 30
            }
        }
    }
    let symbol: Symbol
    let enabled: Bool

    var body: some View {
        Canvas { context, size in
            switch symbol {
            case .shortcuts:
                drawShortcutKeys(in: context)
            case .threeFingerSwipe:
                drawSwipe(in: context)
            case .clipboardSync:
                drawClipboardSync(in: context, size: size)
            }
            if !enabled {
                var slash = Path()
                slash.move(to: CGPoint(x: size.width / 2 - 8.5, y: 1))
                slash.addLine(to: CGPoint(x: size.width / 2 + 8.5, y: size.height - 1))
                // Separate the slash from the artwork on either button background.
                context.blendMode = .clear
                context.stroke(slash, with: .foreground, style: StrokeStyle(lineWidth: 3.8, lineCap: .round))
                context.blendMode = .normal
                context.stroke(slash, with: .foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
        }
        .frame(width: symbol.width, height: 18)
    }

    private func drawClipboardSync(in context: GraphicsContext, size: CGSize) {
        for board in [CGRect(x: 1, y: 7.5, width: 9, height: 9.75),
                      CGRect(x: 20, y: 2.5, width: 9, height: 9.75)] {
            context.stroke(Path(roundedRect: board, cornerRadius: 1.6), with: .foreground, lineWidth: 1.35)
            let clip = CGRect(x: board.midX - 2.25, y: board.minY - 1.75, width: 4.5, height: 3)
            context.fill(Path(roundedRect: clip, cornerRadius: 1), with: .foreground)

            var cutout = context
            cutout.blendMode = .clear
            cutout.fill(Path(roundedRect: clip.insetBy(dx: 1, dy: 1), cornerRadius: 0.5), with: .foreground)

            let writing = Path { path in
                path.move(to: CGPoint(x: board.minX + 2.5, y: board.minY + 4.4))
                path.addLine(to: CGPoint(x: board.maxX - 2.5, y: board.minY + 4.4))
                path.move(to: CGPoint(x: board.minX + 2.5, y: board.minY + 6.7))
                path.addLine(to: CGPoint(x: board.midX, y: board.minY + 6.7))
            }
            context.stroke(writing, with: .foreground, style: StrokeStyle(lineWidth: 0.85, lineCap: .round))
        }

        let arrow = Path { path in
            path.move(to: CGPoint(x: 6.8, y: 4.2))
            path.addCurve(to: CGPoint(x: 17.4, y: 5), control1: CGPoint(x: 9.7, y: 0),
                          control2: CGPoint(x: 14.7, y: 0.2))
            path.move(to: CGPoint(x: 17.4, y: 1.9))
            path.addLine(to: CGPoint(x: 17.4, y: 5))
            path.addLine(to: CGPoint(x: 14.4, y: 4.5))
        }
        let stroke = StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round)
        context.stroke(arrow, with: .foreground, style: stroke)
        let halfTurn = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: size.width, ty: size.height)
        context.stroke(arrow.applying(halfTurn), with: .foreground, style: stroke)
    }

    private func drawShortcutKeys(in context: GraphicsContext) {
        for x in [1.0, 25.5] {
            let cap = CGRect(x: x, y: 2.5, width: 13.5, height: 13)
            context.stroke(Path(roundedRect: cap, cornerRadius: 2.4), with: .foreground, lineWidth: 1.3)
        }
        context.draw(Image(systemName: "command"), in: CGRect(x: 3.5, y: 4.7, width: 8.5, height: 8.6))
        var plus = Path()
        plus.move(to: CGPoint(x: 17.25, y: 9))
        plus.addLine(to: CGPoint(x: 22.75, y: 9))
        plus.move(to: CGPoint(x: 20, y: 6.25))
        plus.addLine(to: CGPoint(x: 20, y: 11.75))
        context.stroke(plus, with: .foreground, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
    }

    private func drawSwipe(in context: GraphicsContext) {
        for rect in [CGRect(x: 2.5, y: 11, width: 4.5, height: 6.5),
                     CGRect(x: 8.75, y: 8.75, width: 4.5, height: 8.75),
                     CGRect(x: 15, y: 10, width: 4.5, height: 7.5)] {
            context.fill(Path(roundedRect: rect, cornerRadius: rect.width / 2), with: .foreground)
        }
        var arrow = Path()
        arrow.move(to: CGPoint(x: 11, y: 6.6))
        arrow.addLine(to: CGPoint(x: 11, y: 0.9))
        arrow.move(to: CGPoint(x: 8.1, y: 3.8))
        arrow.addLine(to: CGPoint(x: 11, y: 0.9))
        arrow.addLine(to: CGPoint(x: 13.9, y: 3.8))
        context.stroke(arrow, with: .foreground, style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
    }
}
#endif
