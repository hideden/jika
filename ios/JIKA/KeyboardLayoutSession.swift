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

struct SessionKeyboardLayoutSettings<DefaultsButton: View, BuiltInControls: View>: View {
    @ObservedObject var session: KeyboardLayoutSession
    @ObservedObject private var library = KeyboardLayoutLibrary.shared
    let defaultsButton: DefaultsButton
    @ViewBuilder var modeControls: (_ isBuiltIn: Bool) -> BuiltInControls

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                layoutPicker.fixedSize(horizontal: true, vertical: false)
                defaultsButton.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 0) {
                layoutPicker
                defaultsButton
            }
        }
        modeControls(session.effectiveChoice(in: library) == nil)
    }

    private var layoutPicker: some View {
        let choices = library.choices
        let selected = Binding<KeyboardLayoutSession.Selection>(get: {
            if case .imported(let choice) = session.selection, !choices.contains(choice) { return .useDefault }
            return session.selection
        }, set: { session.selection = $0 })
        return Menu {
            Picker("keyboard.library.session", selection: selected) {
                title(for: .useDefault).tag(KeyboardLayoutSession.Selection.useDefault)
                title(for: .builtIn).tag(KeyboardLayoutSession.Selection.builtIn)
                ForEach(choices) { choice in
                    title(for: .imported(choice)).tag(KeyboardLayoutSession.Selection.imported(choice))
                }
            }
            .pickerStyle(.inline)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("keyboard.library.session")
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                }
                title(for: selected.wrappedValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.subheadline)
        .accessibilityLabel("keyboard.library.session")
        .accessibilityValue(title(for: selected.wrappedValue))
        .accessibilityIdentifier("\(session.target.rawValue).settings.keyboard.layout")
    }

    private func title(for selection: KeyboardLayoutSession.Selection) -> Text {
        switch selection {
        case .useDefault: Text("keyboard.library.follow.default")
        case .builtIn: Text(session.target.builtInTitle)
        case .imported(let choice): Text(verbatim: library.title(for: choice))
        }
    }
}
