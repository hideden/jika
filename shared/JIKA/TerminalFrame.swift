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
    let status: TerminalProgramStatus?
    /// Host Unix seconds. Older peers omit this field. It stays constant across
    /// catalog refreshes, even when a program reports progress or changes title.
    let statusStartedAt: TimeInterval?

    init(id: UUID, number: Int, title: String, status: TerminalProgramStatus? = nil,
         statusStartedAt: TimeInterval? = nil) {
        self.id = id
        self.number = number
        self.status = status
        self.statusStartedAt = statusStartedAt
        let cleaned = String(title.unicodeScalars.filter { !Self.excludedTitleCharacters.contains($0) })
        var shortened = ""
        for character in cleaned {
            guard shortened.utf8.count + String(character).utf8.count <= Self.maxTitleBytes else { break }
            shortened.append(character)
        }
        self.title = shortened.isEmpty ? L("terminal.title") : shortened
    }

    fileprivate var isValid: Bool {
        if let statusStartedAt {
            // Keep untrusted dates in the range 1970...9999 before formatting.
            guard status != nil, (0..<253_402_300_800).contains(statusStartedAt) else { return false }
        }
        return number > 0 && !title.isEmpty && title.utf8.count <= Self.maxTitleBytes &&
            !title.unicodeScalars.contains(where: Self.excludedTitleCharacters.contains)
    }
}

/// Untrusted display hints for an open terminal viewer. Never use these as a
/// process name, a file-system location, or a title for a destructive action.
struct TerminalTabDetails: Codable, Equatable {
    let title: String?
    let directory: String?

    init(title: String?, directory: String?) {
        self.title = Self.displayText(title)
        self.directory = Self.displayText(directory, limit: 1024)
    }

    static func displayText(_ value: String?, limit: Int = 512) -> String? {
        guard let value, value.utf16.count <= limit,
              !value.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
                  $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
              }) else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var isValid: Bool {
        self == Self(title: title, directory: directory)
    }

    var folderName: String? {
        guard let directory, directory != "~", directory != "/" else { return nil }
        return directory.split(separator: "/").last.map(String.init)
    }
}

// This protocol lives on the reliable peerlink.terminal.v1 channel. Every
// stream frame carries an attachment ID so data from an old selection is ignored.
enum TerminalFrame: Codable, Equatable {
    case permission(Bool, allowsInput: Bool? = nil, supportsSplit: Bool? = nil, maximumAttachments: Int? = nil,
                    supportsAlerts: Bool? = nil, supportsDisplayResume: Bool? = nil, pushChallenge: UUID? = nil)
    // Only sent after the receiving Mac advertises a fresh challenge in permission.
    // Does not require or confer terminal access or an alert subscription.
    case pushSetup(challenge: UUID, request: UUID, sealedGrant: String)
    case alertSubscription(id: UUID, grant: APNSGateway.Envelope?)
    case alertResult(id: UUID, accepted: Bool)
    // Read the existing catalog without starting a shell (notifications and handoff).
    case requestAlertTabs
    // An absent key preserves the original permission request on older hosts.
    case requestPermission(supportsLiveAlerts: Bool? = nil, notificationActions: Bool? = nil,
                           wantsTabDetails: Bool? = nil)
    case liveAlert(TerminalNotice)
    case requestTabs
    case tabs([TerminalTabInfo], more: Bool = false, allowsCreation: Bool = false)
    // Separate from the generic catalog, including the one used by notifications.
    case tabDetails(tabID: UUID, details: TerminalTabDetails)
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
    case outputFlow(id: UUID, preservesDisplay: Bool? = nil)
    // Only sent to a registered host that advertised support in permission.
    case suspendOutput(id: UUID)
    case resumeOutput(id: UUID, newID: UUID)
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
    static let displayTimeout = "terminal.remote.display.timeout"

    /// Frames queued on the host which must retain their order within one attachment.
    var hostAttachmentID: UUID? {
        switch self {
        case let .output(id, _), let .grid(id, _, _), let .sizeControl(id, _, _),
             let .appearance(id, _), let .opened(id), let .outputFlow(id, _):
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
        case let .tabDetails(_, details): return details.isValid
        case let .input(_, bytes), let .output(_, bytes):
            return !bytes.isEmpty && bytes.count <= Self.maxChunk
        case let .outputConsumed(_, bytes):
            return (1...Self.outputWindow).contains(bytes)
        case let .resumeOutput(id, newID):
            return id != newID
        case let .ended(_, reason):
            return reason.utf8.count <= 1024
        case let .appearance(_, profile):
            return profile.isValid
        case let .pushSetup(_, _, sealedGrant):
            return (1...4096).contains(sealedGrant.utf8.count)
        case let .alertSubscription(_, grant):
            guard let grant else { return true }
            return (1...3072).contains(grant.body.utf8.count) && grant.signature.utf8.count == 86
        case .liveAlert(let notice): return notice.isValid
        case .alertResult, .requestAlertTabs: return true
        case .close, .opened, .requestTabs, .createTab, .tabCreated, .closeTab, .tabCloseRejected,
             .permission, .requestPermission, .sizeControl, .outputFlow, .suspendOutput:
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
