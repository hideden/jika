import Foundation
import WebKit

/// The terminal and the screen viewer offer the same symbols and Control chords.
enum ProgrammingAccessory {
    struct Shortcut: Encodable {
        let letter: GuestInputFrame.Key
        let title: String
        let description: String

        init(_ letter: GuestInputFrame.Key, _ description: String) {
            self.letter = letter
            self.title = "Ctrl + \(letter.rawValue.uppercased())"
            self.description = description
        }
    }

    static let symbols = [
        "(", ")", "[", "]", "{", "}", "<", ">",
        "\"", "'", "`", "/", "\\", "|", "&", ";", ":",
        "=", "_", "-", "+", "*", "#", "$", "!", "~", "%",
        "^", "@", "?", ".", ","
    ]

    static let shortcuts = [
        Shortcut(.c, L("terminal.job.interrupt")),
        Shortcut(.d, L("terminal.input.eof")),
        Shortcut(.z, L("terminal.job.suspend")),
        Shortcut(.l, L("terminal.screen.clear")),
        Shortcut(.r, L("terminal.history.search")),
        Shortcut(.a, L("terminal.line.move.start")),
        Shortcut(.e, L("terminal.line.move.end")),
        Shortcut(.u, L("terminal.line.delete.start")),
        Shortcut(.k, L("terminal.line.delete.end")),
        Shortcut(.w, L("terminal.word.delete.previous"))
    ]

    static let terminalShortcuts: [Shortcut] = {
        let keys: [GuestInputFrame.Key] = [.c, .d, .z, .l, .a, .e, .r, .w]
        let byKey = Dictionary(uniqueKeysWithValues: shortcuts.map { ($0.letter, $0) })
        return keys.compactMap { byKey[$0] }
    }()

    private struct Catalog: Encodable {
        let symbols: [String]
        let shortcuts: [Shortcut]
        let terminalKeys: [TerminalAccessoryLayout.Key]
        let terminalDefaultKeys: [String]
    }

    @MainActor
    static let terminalScript: WKUserScript = {
        let catalog = Catalog(symbols: symbols, shortcuts: terminalShortcuts,
                              terminalKeys: TerminalAccessoryLayout.keys, terminalDefaultKeys: TerminalAccessoryLayout.defaultIDs)
        // Encodes only the fixed strings above, using JSON escaping for punctuation.
        let data = try! JSONEncoder().encode(catalog)
        let json = String(decoding: data, as: UTF8.self)
        return WKUserScript(source: "window.jikaProgrammingAccessory = \(json);",
                            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }()
}
