import Combine
import SwiftUI

extension EnvironmentValues {
    @Entry var splitKeyboardHeight: CGFloat = 0
}

/// Keep the keyboard below both panes so changing the input target leaves the keys in place.
@MainActor
struct SplitKeyboardBar: View {
    @ObservedObject var display: TerminalDisplay
    let browser: RemoteBrowserTabs?
    let terminalWritable: Bool
    let setMode: (TerminalPhoneKeyboardMode) -> Void

    @State private var height = ScreenRepeatKeyboard.initialHeight
    @State private var browserTabID: UUID?
    @State private var showsEditingCommands = false

    var body: some View {
        let targetID = browser.map { browserTabID ?? $0.selectedTab.id } ?? display.revision
        VStack(spacing: 0) {
            if browser != nil || (terminalWritable && !display.hasInputDraft) {
                SplitKeyboard(targetID: targetID, send: { frame in
                    if let browser {
                        if browser.selectedTab.id == targetID { browser.sendKeyboardInput(frame) }
                    } else if display.revision == targetID {
                        display.sendKeyboardInput(frame)
                    }
                }, showCommands: {
                    if browser != nil { showsEditingCommands = true }
                    else { display.showKeyboardShortcuts() }
                }, setMode: setMode, heightChanged: { height = $0 })
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .confirmationDialog("keyboard.shortcuts", isPresented: $showsEditingCommands) {
                    Button("action.select.all") { edit(.a) }
                    Button("action.cut") { edit(.x) }
                    Button("action.copy") { edit(.c) }
                    Button("action.paste") { edit(.v) }
                    Button("action.undo") { edit(.z) }
                    Button("menu.edit.redo") { edit(.z, shift: true) }
                }
            }
        }
        .onReceive(browser?.$selectedTab.map(\.id).eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { id in
            if browserTabID != id { browserTabID = id }
        }
        .onChange(of: targetID) { showsEditingCommands = false }
    }

    private func edit(_ key: GuestInputFrame.Key, shift: Bool = false) {
        guard let browser, browser.selectedTab.id == browserTabID else { return }
        browser.sendKeyboardInput(.key(key, modifiers: shift ? [.shift, .command] : [.command]))
    }
}

@MainActor
private struct SplitKeyboard: UIViewRepresentable {
    let targetID: UUID
    let send: (GuestInputFrame) -> Void
    let showCommands: () -> Void
    let setMode: (TerminalPhoneKeyboardMode) -> Void
    let heightChanged: (CGFloat) -> Void

    @MainActor
    final class Coordinator {
        var targetID: UUID?
        var input: ScreenAccessoryInput?
        var held: [GuestInputFrame.Modifier] = []

        func updateTarget(_ id: UUID, send: @escaping (GuestInputFrame) -> Void) {
            guard targetID != id else { return }
            targetID = id
            held = []
            input = ScreenAccessoryInput { [weak self] frame in
                guard let self, targetID == id else { return }
                switch frame {
                case .heldModifiers(let modifiers):
                    held = modifiers
                case let .key(key, modifiers):
                    let flags = GuestInputFrame.Modifier.allCases.filter { self.held.contains($0) || modifiers.contains($0) }
                    send(.key(key, modifiers: flags))
                case .text:
                    send(frame)
                default: break
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ScreenRepeatKeyboard {
        let keyboard = ScreenRepeatKeyboard(scope: .terminal, preservesEditorFocus: true, send: { _ in })
        keyboard.accessibilityIdentifier = "terminal.split.keyboard"
        return keyboard
    }

    func updateUIView(_ keyboard: ScreenRepeatKeyboard, context: Context) {
        context.coordinator.updateTarget(targetID, send: send)
        keyboard.heightChanged = heightChanged
        keyboard.showLocalEditingCommands = showCommands
        // Replacing the input invalidates pending repeats and locked modifiers from the previous pane.
        keyboard.updateControls(input: context.coordinator.input,
                                showSystemKeyboard: { setMode(.system) }, hideKeyboard: { setMode(.closed) })
    }

    static func dismantleUIView(_ keyboard: ScreenRepeatKeyboard, coordinator: Coordinator) {
        keyboard.acceptsInput = { false }
        keyboard.heightChanged = { _ in }
        keyboard.showLocalEditingCommands = nil
        keyboard.cancelRepeating()
        keyboard.updateControls(input: nil, showSystemKeyboard: {}, hideKeyboard: {})
    }
}
