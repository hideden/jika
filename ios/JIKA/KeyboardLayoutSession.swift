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

struct SessionKeyboardLayoutSettings<BuiltInControls: View>: View {
    @ObservedObject var session: KeyboardLayoutSession
    @ObservedObject private var library = KeyboardLayoutLibrary.shared
    @ViewBuilder var modeControls: (_ isBuiltIn: Bool) -> BuiltInControls

    var body: some View {
        let choices = library.choices
        let selected = Binding<KeyboardLayoutSession.Selection>(get: {
            if case .imported(let choice) = session.selection, !choices.contains(choice) { return .useDefault }
            return session.selection
        }, set: { session.selection = $0 })
        Picker("keyboard.library.session", selection: selected) {
            Text("keyboard.library.follow.default").tag(KeyboardLayoutSession.Selection.useDefault)
            Text(session.target.builtInTitle).tag(KeyboardLayoutSession.Selection.builtIn)
            ForEach(choices) { choice in
                Text(verbatim: library.title(for: choice)).tag(KeyboardLayoutSession.Selection.imported(choice))
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("\(session.target.rawValue).settings.keyboard.layout")
        modeControls(session.effectiveChoice(in: library) == nil)
    }
}
