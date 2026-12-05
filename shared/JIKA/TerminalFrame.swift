import Foundation

enum TerminalState: Equatable {
    case idle, opening, active, closed(String)
}

struct TerminalTabInfo: Codable, Equatable, Identifiable {
    static let maximumOpenTabs = 20
    static let maxTitleBytes = 96
    private static let excludedTitleCharacters = CharacterSet.controlCharacters.union(.newlines)

    let id: UUID
    let number: Int
    let title: String

    init(id: UUID, number: Int, title: String) {
        self.id = id
        self.number = number
        let cleaned = String(title.unicodeScalars.filter { !Self.excludedTitleCharacters.contains($0) })
        var shortened = ""
        for character in cleaned {
            guard shortened.utf8.count + String(character).utf8.count <= Self.maxTitleBytes else { break }
            shortened.append(character)
        }
        self.title = shortened.isEmpty ? L("terminal.title") : shortened
    }

    fileprivate var isValid: Bool {
        number > 0 && !title.isEmpty && title.utf8.count <= Self.maxTitleBytes &&
            !title.unicodeScalars.contains(where: Self.excludedTitleCharacters.contains)
    }
}

// This protocol lives on the reliable peerlink.terminal.v1 channel. Every
// stream frame carries an attachment ID so data from an old selection is ignored.
enum TerminalFrame: Codable, Equatable {
    case permission(Bool, allowsInput: Bool? = nil, supportsSplit: Bool? = nil, maximumAttachments: Int? = nil)
    case requestPermission
    case requestTabs
    case tabs([TerminalTabInfo], more: Bool = false, allowsCreation: Bool = false)
    case createTab(requestID: UUID)
    case tabCreated(requestID: UUID, tabID: UUID?)
    case closeTab(tabID: UUID)
    case tabCloseRejected(tabID: UUID)
    // Send extension frames only when the viewer advertises support for them.
    case openTab(id: UUID, tabID: UUID, columns: Int, rows: Int,
                 supportsSharedSize: Bool? = nil, supportsOutputFlow: Bool? = nil)
    case opened(id: UUID)
    case appearance(id: UUID, profile: TerminalAppearance)
    case input(id: UUID, bytes: Data)
    case outputFlow(id: UUID)
    case output(id: UUID, bytes: Data)
    case outputConsumed(id: UUID, bytes: Int)
    case resize(id: UUID, columns: Int, rows: Int)
    case grid(id: UUID, columns: Int, rows: Int)
    case sizeControl(id: UUID, canResize: Bool, shared: Bool)
    case takeSizeControl(id: UUID, columns: Int, rows: Int)
    case close(id: UUID)
    case ended(id: UUID, reason: String)

    static let maxChunk = 8192
    static let maxTabsPerFrame = 48
    static let outputWindow = 256 * 1024

    /// Frames queued on the host which must retain their order within one attachment.
    var hostAttachmentID: UUID? {
        switch self {
        case let .output(id, _), let .grid(id, _, _), let .sizeControl(id, _, _),
             let .appearance(id, _), let .opened(id), let .outputFlow(id):
            return id
        default: return nil
        }
    }

    var isValid: Bool {
        switch self {
        case let .openTab(_, _, columns, rows, _, _), let .resize(_, columns, rows),
             let .grid(_, columns, rows), let .takeSizeControl(_, columns, rows):
            return (1...500).contains(columns) && (1...300).contains(rows)
        case let .tabs(tabs, more, _):
            return (!tabs.isEmpty || !more) && tabs.count <= Self.maxTabsPerFrame &&
                Set(tabs.map(\.id)).count == tabs.count && Set(tabs.map(\.number)).count == tabs.count &&
                tabs.allSatisfy(\.isValid)
        case let .input(_, bytes), let .output(_, bytes):
            return !bytes.isEmpty && bytes.count <= Self.maxChunk
        case let .outputConsumed(_, bytes):
            return (1...Self.outputWindow).contains(bytes)
        case let .ended(_, reason):
            return reason.utf8.count <= 1024
        case let .appearance(_, profile):
            return profile.isValid
        case .close, .opened, .requestTabs, .createTab, .tabCreated, .closeTab, .tabCloseRejected,
             .permission, .requestPermission, .sizeControl, .outputFlow:
            return true
        }
    }

    /// The host sends catalog keys for built-in errors and verbatim text for shell diagnostics.
    static func localizedEndReason(_ reason: String) -> String {
        Bundle.main.localizedString(forKey: reason, value: reason, table: nil)
    }

    static func decode(_ text: String) -> Self? {
        guard text.utf8.count <= 24 * 1024,
              let frame = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              frame.isValid else { return nil }
        return frame
    }
}
