import SwiftUI

/// Key order and visibility for each independently configurable accessory row.
struct TerminalAccessoryLayout: Equatable {
    enum Scope: Equatable {
        case terminal, screenClosed

        var storageKey: String {
            switch self {
            case .terminal: "terminal.accessory.layout"
            case .screenClosed: "screen.keyboard.closedRow.layout"
            }
        }

        fileprivate var keys: [Key] {
            switch self {
            case .terminal: TerminalAccessoryLayout.keys
            case .screenClosed: TerminalAccessoryLayout.screenClosedKeys
            }
        }

        fileprivate var keysByID: [String: Key] {
            switch self {
            case .terminal: TerminalAccessoryLayout.terminalKeysByID
            case .screenClosed: TerminalAccessoryLayout.screenKeysByID
            }
        }
    }

    struct Key: Identifiable, Encodable {
        let id: String
        let label: String
        let accessibilityLabel: String?
        let group: String
    }

    static let keys: [Key] = {
        func named(_ id: String, _ label: String, _ group: String, _ accessibilityLabel: String? = nil) -> Key {
            Key(id: id, label: label, accessibilityLabel: accessibilityLabel, group: group)
        }
        func literals(_ values: [String], _ group: String) -> [Key] {
            values.map { named($0, $0, group) }
        }
        var result = [
            named("ctrl", "Ctrl", "control", "Control"),
            named("escape", "Esc", "control", L("keyboard.escape")),
            named("tab", "Tab", "control", L("keyboard.tab")),
            named("backtab", "⇧Tab", "control", L("keyboard.shift.tab")),
            named("left", "←", "arrows", L("keyboard.left")),
            named("down", "↓", "arrows", L("keyboard.down")),
            named("up", "↑", "arrows", L("keyboard.up")),
            named("right", "→", "arrows", L("keyboard.right"))
        ]
        result += literals(["/", "-", "|", "~", "_", "\\"], "shell")
        result += [
            named("alt", "Alt", "navigation"), named("`", "`", "navigation", L("keyboard.key.backtick")),
            named("home", "Home", "navigation"), named("end", "End", "navigation"),
            named("pageUp", "PgUp", "navigation", "Page Up"), named("pageDown", "PgDn", "navigation", "Page Down")
        ]
        result += literals(["(", ")", "[", "]", "{", "}", "<", ">", "\"", "'"], "symbols")
        let included = Set(result.map(\.id))
        result += literals(ProgrammingAccessory.symbols.filter { !included.contains($0) }, "extras")
        result += [
            named("shortcuts", "⌘", "extras", L("keyboard.shortcuts")), named("enter", "Return", "extras", L("keyboard.return")),
            named("backspace", "Backspace", "extras", L("keyboard.backspace")), named("delete", "Del", "extras", "Delete"),
            named("insert", "Ins", "extras", "Insert"), named("space", "␣", "extras", L("keyboard.space"))
        ]
        result += (1...12).map { named("f\($0)", "F\($0)", "extras") }
        return result
    }()

    static let defaultIDs = keys.filter { $0.group != "extras" }.map(\.id)
    static let standard = TerminalAccessoryLayout()
    private static let terminalKeysByID = Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0) })
    private static let screenClosedKeys: [Key] = {
        func key(_ id: String, _ label: String, _ name: String, optional: Bool = false) -> Key {
            Key(id: id, label: label, accessibilityLabel: name, group: optional ? "extras" : "closed")
        }
        return [
            key("dictation", L("keyboard.dictation"), L("keyboard.dictation")),
            key("paste", L("action.paste"), L("action.paste")),
            key("escape", "Esc", L("keyboard.escape")),
            // Tab and ⇧Tab are off by default; they can be added back in the row's settings.
            key("tab", "Tab", L("keyboard.tab"), optional: true),
            key("backtab", "⇧Tab", L("keyboard.shift.tab"), optional: true),
            key("left", "←", L("keyboard.left")), key("down", "↓", L("keyboard.down")),
            key("up", "↑", L("keyboard.up")), key("right", "→", L("keyboard.right")),
            key("commandEnter", "⌘⏎", "Command+Enter"), key("enter", "⏎", L("keyboard.return")),
            key("command", "⌘", "Command", optional: true), key("shift", "⇧", "Shift", optional: true),
            key("alt", "⌥", "Option", optional: true), key("ctrl", "⌃", "Control", optional: true),
            key("backspace", "⌫", L("keyboard.backspace"), optional: true), key("delete", "⌦", "Delete", optional: true),
            key("space", "␣", L("keyboard.space"), optional: true), key("home", "Home", "Home", optional: true),
            key("end", "End", "End", optional: true), key("pageUp", "PgUp", "Page Up", optional: true),
            key("pageDown", "PgDn", "Page Down", optional: true),
            key("shortcuts", "❖", L("keyboard.shortcuts"), optional: true)
        ]
    }()
    private static let screenKeysByID = Dictionary(uniqueKeysWithValues: screenClosedKeys.map { ($0.id, $0) })

    let scope: Scope
    private(set) var order: [String]
    private(set) var hidden: Set<String>
    var visibleIDs: [String] { order.filter { !hidden.contains($0) } }
    var orderedKeys: [Key] { order.compactMap { scope.keysByID[$0] } }
    var visibleKeys: [Key] { visibleIDs.compactMap { scope.keysByID[$0] } }

    init(scope: Scope = .terminal, order: [String] = [], hidden: Set<String>? = nil) {
        self.scope = scope
        let knownKeys = scope.keysByID
        var seen = Set<String>()
        var storedOrder = order
        if scope == .screenClosed {
            if !storedOrder.contains("dictation") { storedOrder.insert("dictation", at: 0) }
            if !storedOrder.contains("paste"), let mic = storedOrder.firstIndex(of: "dictation") {
                storedOrder.insert("paste", at: mic + 1)
            }
        }
        let valid = storedOrder.filter { knownKeys[$0] != nil && seen.insert($0).inserted }
        self.order = valid + scope.keys.map(\.id).filter { !seen.contains($0) }
        let defaultHidden = Set(scope.keys.filter { $0.group == "extras" }.map(\.id))
        if let hidden {
            // Give newly added keys their standard visibility when an existing layout is loaded.
            self.hidden = hidden.intersection(knownKeys.keys).union(defaultHidden.subtracting(seen))
        } else {
            self.hidden = defaultHidden
        }
    }

    mutating func setVisible(_ value: Bool, id: String) {
        guard scope.keysByID[id] != nil else { return }
        if value { hidden.remove(id) } else { hidden.insert(id) }
    }

    mutating func move(from offsets: IndexSet, to destination: Int) {
        order.move(fromOffsets: offsets, toOffset: destination)
    }
}

@MainActor
final class TerminalAccessoryPreferences: ObservableObject {
    static let shared = TerminalAccessoryPreferences()
    static let screenClosed = TerminalAccessoryPreferences(scope: .screenClosed)
    /// Version 2 took Tab and ⇧Tab out of the screen-sharing closed row's defaults.
    private static let storageVersion = 2
    @Published private(set) var layout: TerminalAccessoryLayout
    private let defaults: UserDefaults

    init(scope: TerminalAccessoryLayout.Scope = .terminal, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.dictionary(forKey: scope.storageKey),
           let order = stored["order"] as? [String], var hidden = (stored["hidden"] as? [String]).map(Set.init) {
            if scope == .screenClosed, (stored["version"] as? Int ?? 1) < 2 { hidden.formUnion(["tab", "backtab"]) }
            layout = TerminalAccessoryLayout(scope: scope, order: order, hidden: hidden)
        } else {
            layout = TerminalAccessoryLayout(scope: scope)
        }
    }

    func save(_ next: TerminalAccessoryLayout) {
        guard next.scope == layout.scope, next != layout else { return }
        defaults.set(["order": next.order, "hidden": next.hidden.sorted(), "version": Self.storageVersion] as [String: Any],
                     forKey: next.scope.storageKey)
        layout = next
    }
}

#if os(iOS)
struct TerminalAccessorySettings: View {
    @ObservedObject var preferences: TerminalAccessoryPreferences = .shared
    @Environment(\.dismiss) private var dismiss

    private var isScreen: Bool { preferences.layout.scope == .screenClosed }
    private var idPrefix: String { isScreen ? "screen.closedRow" : "terminal.accessory" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(preferences.layout.orderedKeys) { key in
                        Toggle(isOn: Binding(get: { !preferences.layout.hidden.contains(key.id) }, set: { visible in
                            var layout = preferences.layout
                            layout.setVisible(visible, id: key.id)
                            preferences.save(layout)
                        })) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: key.id == "shortcuts" && !isScreen ? L("terminal.shortcuts.label") : key.label)
                                    .font(.body.monospaced())
                                if !isScreen && key.id == "ctrl" {
                                    Text("keyboard.modifier.shortcuts.hint")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if isScreen, let name = key.accessibilityLabel, name != key.label {
                                    Text(verbatim: name).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityLabel(key.accessibilityLabel ?? key.label)
                        .accessibilityIdentifier(idPrefix + ".toggle." + key.id)
                    }
                    .onMove { offsets, destination in
                        var layout = preferences.layout
                        layout.move(from: offsets, to: destination)
                        preferences.save(layout)
                    }
                } header: {
                    Text("keyboard.keys.order")
                } footer: {
                    Text("keyboard.keys.reorder.hint")
                    if isScreen {
                        Text("keyboard.collapsed.fixed.keys.hint")
                    }
                }
                let standard = TerminalAccessoryLayout(scope: preferences.layout.scope)
                Button("keyboard.layout.restore") { preferences.save(standard) }
                    .disabled(preferences.layout == standard)
                    .accessibilityIdentifier(idPrefix + ".reset")
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(isScreen ? L("keyboard.collapsed.row") : L("keyboard.accessory.keys"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}
#endif
