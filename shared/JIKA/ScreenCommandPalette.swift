import SwiftUI

struct ScreenCommand: Identifiable {
    let id: String
    let title: String
    let chord: String?
    let frame: GuestInputFrame

    init(id: String, title: String, chord: String, key: GuestInputFrame.Key, modifiers: [GuestInputFrame.Modifier]) {
        self.id = id
        self.title = title
        self.chord = chord
        self.frame = .key(key, modifiers: modifiers)
    }

    init(_ action: ScreenSystemAction) {
        id = action.rawValue
        title = action.title
        chord = nil
        frame = .systemAction(action)
    }

    static let editing = [
        Self(id: "copy", title: L("action.copy"), chord: "⌘C", key: .c, modifiers: [.command]),
        Self(id: "paste", title: L("action.paste"), chord: "⌘V", key: .v, modifiers: [.command]),
        Self(id: "cut", title: L("action.cut"), chord: "⌘X", key: .x, modifiers: [.command]),
        Self(id: "undo", title: L("action.undo"), chord: "⌘Z", key: .z, modifiers: [.command]),
        Self(id: "redo", title: L("menu.edit.redo"), chord: "⇧⌘Z", key: .z, modifiers: [.shift, .command]),
        Self(id: "selectAll", title: L("action.select.all"), chord: "⌘A", key: .a, modifiers: [.command])
    ]
    static let navigation = [
        Self(id: "switchApp", title: L("shortcut.switch.apps"), chord: "⌘Tab", key: .tab, modifiers: [.command]),
        Self(id: "spotlight", title: "Spotlight", chord: "⌘Space", key: .space, modifiers: [.command])
    ]
    static let windowAndApp = [
        Self(id: "closeWindow", title: L("menu.window.close"), chord: "⌘W", key: .w, modifiers: [.command]),
        Self(id: "quit", title: L("shortcut.quit.app"), chord: "⌘Q", key: .q, modifiers: [.command]),
        Self(id: "forceQuit", title: L("shortcut.force.quit"), chord: "⌥⌘Esc", key: .escape, modifiers: [.option, .command])
    ]
}

#if os(iOS)
extension ScreenCommand {
    static let controlCommands = ProgrammingAccessory.terminalShortcuts.map {
        Self(id: "control." + $0.letter.rawValue, title: $0.description, chord: $0.title,
             key: $0.letter, modifiers: [.control])
    }
    static let all = editing + navigation + ScreenSystemAction.allCases.map(Self.init) + windowAndApp + controlCommands
}

/// Only the list intercepts taps. A tap on the shared image can still be a Command-click.
struct ScreenCommandPalette: View {
    @ObservedObject var input: ScreenAccessoryInput
    let available: CGSize

    var body: some View {
        if input.showsCommands { list }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(ScreenCommand.all) { action in
                    if action.id == ScreenCommand.controlCommands.first?.id { Divider() }
                    Button {
                        input.performCommand(action.frame)
                    } label: {
                        HStack(spacing: 12) {
                            Text(verbatim: action.title).font(.callout)
                            Spacer(minLength: 0)
                            if let chord = action.chord {
                                Text(verbatim: chord)
                                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("screen.controls.command." + action.id)
                }
            }
        }
        .frame(width: min(320, max(0, available.width - 8)),
               height: min(320, available.height * 0.60))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("control.mac.shortcuts")
        .accessibilityAction(.escape) { input.dismissCommands() }
    }
}
#endif
