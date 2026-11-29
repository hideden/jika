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
        Shortcut(.c, L("割り込み")),
        Shortcut(.d, L("入力の終端（EOF）")),
        Shortcut(.z, L("ジョブを一時停止")),
        Shortcut(.l, L("画面をクリア")),
        Shortcut(.r, L("履歴を逆検索")),
        Shortcut(.a, L("行頭へ移動")),
        Shortcut(.e, L("行末へ移動")),
        Shortcut(.u, L("行頭まで削除")),
        Shortcut(.k, L("行末まで削除")),
        Shortcut(.w, L("手前の単語を削除"))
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
