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
            named("escape", "Esc", "control", L("エスケープ")),
            named("tab", "Tab", "control", L("タブキー")),
            named("backtab", "⇧Tab", "control", L("シフト＋タブ")),
            named("left", "←", "arrows", L("左矢印")),
            named("down", "↓", "arrows", L("下矢印")),
            named("up", "↑", "arrows", L("上矢印")),
            named("right", "→", "arrows", L("右矢印"))
        ]
        result += literals(["/", "-", "|", "~", "_", "\\"], "shell")
        result += [
            named("alt", "Alt", "navigation"), named("`", "`", "navigation", L("バッククォート")),
            named("home", "Home", "navigation"), named("end", "End", "navigation"),
            named("pageUp", "PgUp", "navigation", "Page Up"), named("pageDown", "PgDn", "navigation", "Page Down")
        ]
        result += literals(["(", ")", "[", "]", "{", "}", "<", ">", "\"", "'"], "symbols")
        let included = Set(result.map(\.id))
        result += literals(ProgrammingAccessory.symbols.filter { !included.contains($0) }, "extras")
        result += [
            named("shortcuts", "⌘", "extras", L("ショートカット")), named("enter", "Return", "extras", L("リターン")),
            named("backspace", "Backspace", "extras", L("バックスペース")), named("delete", "Del", "extras", "Delete"),
            named("insert", "Ins", "extras", "Insert"), named("space", "␣", "extras", L("スペース"))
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
            key("dictation", L("音声入力下書き"), L("音声入力下書き")),
            key("escape", "Esc", L("エスケープ")), key("tab", "Tab", L("タブキー")),
            key("backtab", "⇧Tab", L("シフト＋タブ")),
            key("left", "←", L("左矢印")), key("down", "↓", L("下矢印")),
            key("up", "↑", L("上矢印")), key("right", "→", L("右矢印")),
            key("commandEnter", "⌘⏎", "Command+Enter"), key("enter", "⏎", L("リターン")),
            key("command", "⌘", "Command", optional: true), key("shift", "⇧", "Shift", optional: true),
            key("alt", "⌥", "Option", optional: true), key("ctrl", "⌃", "Control", optional: true),
            key("backspace", "⌫", L("バックスペース"), optional: true), key("delete", "⌦", "Delete", optional: true),
            key("space", "␣", L("スペース"), optional: true), key("home", "Home", "Home", optional: true),
            key("end", "End", "End", optional: true), key("pageUp", "PgUp", "Page Up", optional: true),
            key("pageDown", "PgDn", "Page Down", optional: true),
            key("shortcuts", "❖", L("ショートカット"), optional: true)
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
        // Place the mic beside the keyboard switches when upgrading a saved screen row.
        let storedOrder = scope == .screenClosed && !order.contains("dictation") ? ["dictation"] + order : order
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
    @Published private(set) var layout: TerminalAccessoryLayout
    private let defaults: UserDefaults

    init(scope: TerminalAccessoryLayout.Scope = .terminal, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.dictionary(forKey: scope.storageKey),
           let order = stored["order"] as? [String], let hidden = stored["hidden"] as? [String] {
            layout = TerminalAccessoryLayout(scope: scope, order: order, hidden: Set(hidden))
        } else {
            layout = TerminalAccessoryLayout(scope: scope)
        }
    }

    func save(_ next: TerminalAccessoryLayout) {
        guard next.scope == layout.scope, next != layout else { return }
        defaults.set(["order": next.order, "hidden": next.hidden.sorted()], forKey: next.scope.storageKey)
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
                                Text(verbatim: key.id == "shortcuts" && !isScreen ? L("⌘  ショートカット") : key.label)
                                    .font(.body.monospaced())
                                if !isScreen && key.id == "ctrl" {
                                    Text("タップでショートカット一覧、ダブルタップでロック")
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
                    Text("表示と並び順")
                } footer: {
                    Text("表示するキーをオンにします。右端のハンドルをドラッグすると順序を変更できます。")
                    if isScreen {
                        Text("先頭の独自キーボードと地球儀は固定です。")
                    }
                }
                let standard = TerminalAccessoryLayout(scope: preferences.layout.scope)
                Button("標準の配置に戻す") { preferences.save(standard) }
                    .disabled(preferences.layout == standard)
                    .accessibilityIdentifier(idPrefix + ".reset")
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(isScreen ? L("最小表示のキー") : L("補助キー"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}
#endif
