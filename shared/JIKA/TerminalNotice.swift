import Foundation

/// Only these actions can be offered. A URL always goes through the sending
/// Mac's existing JIKA browser tunnel. An arbitrary system URL never opens.
enum NotificationDestination: Codable, Equatable {
    case home, screen, files, browser(String)

    init?(argument: String) {
        switch argument {
        case "home": self = .home
        case "screen": self = .screen
        case "files": self = .files
        default:
            self = .browser(argument)
            guard isValid else { return nil }
        }
    }

    var isValid: Bool {
        if case .browser(let value) = self {
            return !value.unicodeScalars.contains {
                $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
                $0.properties.isWhitespace
            } && PeerPresentation.browser(value).webURL != nil
        }
        return true
    }

    var template: TerminalNotificationPreview.Template {
        switch self {
        case .home: .home
        case .screen: .screen
        case .files: .files
        case .browser: .browser
        }
    }

    var defaultMessage: String { String(localized: String.LocalizationValue("notification.open." + template.rawValue)) }
}

/// Exactly one destination. A terminal uses its original UUID, while a
/// non-terminal notification never carries a dummy or inferred shell ID.
struct TerminalNotice: Codable, Equatable, Identifiable {
    let id: UUID
    let tab: UUID?
    let action: NotificationDestination?
    let status: TerminalProgramStatus
    let message: String?

    init(id: UUID = UUID(), tab: UUID, status: TerminalProgramStatus, message: String? = nil) {
        self.id = id
        self.tab = tab
        self.action = nil
        self.status = status
        self.message = message
    }

    init(action: NotificationDestination, message: String? = nil) {
        self.id = UUID()
        self.tab = nil
        self.action = action
        self.status = .done
        self.message = message
    }

    var isValid: Bool { Self.isValid(tab: tab, action: action, status: status, message: message) }

    static func isValid(tab: UUID?, action: NotificationDestination?, status: TerminalProgramStatus, message: String?) -> Bool {
        guard status.requiresAttention, (tab == nil) != (action == nil) else { return false }
        if let action, status != .done || !action.isValid { return false }
        guard let message else { return true }
        return status == .done && TerminalNotificationPreview.validText(message)
    }
}
