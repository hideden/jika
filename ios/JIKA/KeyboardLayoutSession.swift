import SwiftUI

/// Overrides belong to the connection, so returning to a live session keeps its layout.
@MainActor
final class KeyboardLayoutSession: ObservableObject {
    enum Selection: Hashable {
        case useDefault
        case builtIn
        case imported(KeyboardLayoutChoice)
    }

    let target: KeyboardLayoutTarget
    @Published var selection: Selection = .useDefault

    init(_ target: KeyboardLayoutTarget) { self.target = target }

    func effectiveChoice(in library: KeyboardLayoutLibrary) -> KeyboardLayoutChoice? {
        switch selection {
        case .builtIn: return nil
        case .useDefault: return library.defaultChoice(for: target)
        case .imported(let choice):
            return library.contains(choice) ? choice : library.defaultChoice(for: target)
        }
    }

    func reset() {
        if selection != .useDefault { selection = .useDefault }
    }
}

struct ActiveKeyboardLayout {
    var choice: KeyboardLayoutChoice?
    var definition: [String: Any]?
    var revision: Data?
}

extension EnvironmentValues {
    @Entry var activeKeyboardLayout = ActiveKeyboardLayout()
}

struct SessionKeyboardLayout: ViewModifier {
    @ObservedObject var session: KeyboardLayoutSession
    @ObservedObject private var library = KeyboardLayoutLibrary.shared

    init(_ session: KeyboardLayoutSession) {
        self.session = session
    }

    func body(content: Content) -> some View {
        let choice = session.effectiveChoice(in: library)
        let file = choice.flatMap { library.file(for: $0) }
        content.environment(\.activeKeyboardLayout, ActiveKeyboardLayout(choice: choice, definition: file?.definition, revision: file?.revision))
    }
}

/// One row for the layout in use. The default comes from the layout library and the menu changes it for this
/// connection only, so the row always names the layout that is in use and the note says which of the two it is.
struct SessionKeyboardLayoutSettings<BuiltInControls: View>: View {
    @ObservedObject var session: KeyboardLayoutSession
    @ObservedObject private var library = KeyboardLayoutLibrary.shared
    @Environment(\.locale) private var locale
    let defaultsID: String
    let editDefaults: () -> Void
    @ViewBuilder var modeControls: (_ isBuiltIn: Bool) -> BuiltInControls

    private var selection: KeyboardLayoutSession.Selection {
        if case .imported(let choice) = session.selection, !library.choices.contains(choice) { return .useDefault }
        return session.selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent {
                layoutMenu
            } label: {
                Text("keyboard.session.layout").accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            note
        }
        modeControls(session.effectiveChoice(in: library) == nil)
    }

    private var layoutMenu: some View {
        let selected = Binding<KeyboardLayoutSession.Selection>(get: { selection }, set: { session.selection = $0 })
        let inUse = title(of: session.effectiveChoice(in: library))
        return Menu {
            Picker("keyboard.session.layout", selection: selected) {
                Text(.keyboardSessionDefaultNamed(defaultTitle)).tag(KeyboardLayoutSession.Selection.useDefault)
                Section("keyboard.session.override") {
                    Text(session.target.builtInTitle).tag(KeyboardLayoutSession.Selection.builtIn)
                    ForEach(library.choices) { choice in
                        Text(verbatim: library.title(for: choice)).tag(KeyboardLayoutSession.Selection.imported(choice))
                    }
                }
            }
            .pickerStyle(.inline)
            Section {
                Button(action: editDefaults) {
                    Label("keyboard.session.edit.defaults", systemImage: "gearshape")
                }
                .accessibilityIdentifier(defaultsID)
            }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: inUse)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(JIKAStyle.accentText)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel("keyboard.session.layout")
        .accessibilityValue(Text(verbatim: inUse))
        .accessibilityHint(selection == .useDefault ? Text("keyboard.session.default.note")
                           : Text("keyboard.session.override.note") + Text(verbatim: " ") + Text(.keyboardSessionDefaultValue(defaultTitle)))
        .accessibilityIdentifier("\(session.target.rawValue).settings.keyboard.layout")
    }

    @ViewBuilder private var note: some View {
        if selection == .useDefault {
            Text("keyboard.session.default.note")
                .font(.footnote)
                .foregroundStyle(JIKAStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        } else {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("keyboard.session.override.note")
                    Text(.keyboardSessionDefaultValue(defaultTitle))
                }
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(JIKAStyle.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
                Button("keyboard.session.use.default") { session.reset() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(JIKAStyle.accentText)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .fixedSize()
                    .accessibilityIdentifier("\(session.target.rawValue).settings.keyboard.useDefault")
            }
        }
    }

    private var defaultTitle: String { title(of: library.defaultChoice(for: session.target)) }

    private func title(of choice: KeyboardLayoutChoice?) -> String {
        guard let choice else {
            var builtIn = session.target.builtInTitle
            builtIn.locale = locale
            return String(localized: builtIn)
        }
        return library.title(for: choice)
    }
}
