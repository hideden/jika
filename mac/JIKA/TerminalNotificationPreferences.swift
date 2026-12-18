import Foundation

/// The switch is durable. Readiness follows the current grant or live link.
struct TerminalNotificationPreference {
    enum Delivery: String {
        case unavailable, off, blocked, waiting, push, live
    }

    let enabled: Bool
    let delivery: Delivery
    private(set) var previewRegistered = false
    private(set) var supportsActions = false

    @MainActor
    init(model: SessionModel, peer: String) {
        guard let device = model.terminalPerson(for: peer)?.devices.first(where: { $0.id == peer }),
              device.isListed == true else {
            enabled = false
            delivery = .unavailable
            return
        }
        enabled = device.receivesTerminalNotifications
        if !enabled { delivery = .off }
        else {
            let actions = model.terminalNotificationRoute(for: peer, action: .home)
            supportsActions = actions != nil
            switch actions ?? model.terminalNotificationRoute(for: peer) {
            case .mac: delivery = .live
            case .phone(_, let registered):
                delivery = .push
                previewRegistered = registered
            case nil: delivery = model.receiverServices(for: peer).terminalEnabled ? .waiting : .blocked
            }
        }
    }

    var flag: String { delivery == .unavailable ? "-" : enabled ? "on" : "off" }
}

extension MacMCPService {
    func notificationPeer(named target: String) throws -> MCPPeer {
        let candidates = MCPPeer.all(in: connections)
        if let exact = candidates.first(where: { $0.id == target }) { return exact }
        let matches = candidates.filter { $0.name.localizedCaseInsensitiveCompare(target) == .orderedSame }
        guard matches.count == 1 else {
            throw MCPFailure("Choose one notification recipient by exact name or full peer ID from 'jika list'.")
        }
        return matches[0]
    }

    func updateNotificationRecipient(_ peer: MCPPeer, enabled: Bool) throws -> TerminalNotificationPreference {
        try Task.checkCancellation()
        let setup = connections.setup
        guard setup.mcpRegistration(for: peer.id) == peer.registration,
              setup.setReceiverTerminalNotifications(enabled, for: peer.id) else {
            throw MCPFailure("Unable to save notifications. Check this device in Access Permissions.")
        }
        return TerminalNotificationPreference(model: setup, peer: peer.id)
    }

    func commandTerminal(tab: String?, terminal: UUID?) throws -> LocalTerminalSession {
        // Never use the environment alone to select a shell. Check its kernel-derived parent chain.
        guard let terminal, let tab, UUID(uuidString: tab) == terminal,
              let shell = terminals.terminals.first(where: { $0.id == terminal })?.terminal,
              shell.canNotify else { throw MCPFailure("Run this command from its original, approved JIKA terminal tab.") }
        return shell
    }

    func notificationCommand(_ request: [String: String], terminal: UUID?) async throws -> String {
        let enabled: Bool?
        switch request["action"] {
        case "on": enabled = true
        case "off": enabled = false
        case "status": enabled = nil
        default: throw MCPFailure("Choose on, off or status.")
        }
        if let name = request["target"] {
            guard request["tab"] == nil else { throw MCPFailure("Specify either a device or the current tab.") }
            let peer = try notificationPeer(named: name)
            let label = CommandApprovalRequest.display(peer.label)
            var preference = TerminalNotificationPreference(model: connections.setup, peer: peer.id)
            if let enabled, preference.enabled != enabled {
                let title = L(enabled ? "command.notification.enable" : "command.notification.disable")
                let rows = [Self.destination(label), Self.requester("jika notification device")]
                guard try await approve(CommandApprovalRequest(title: title, rows: rows), terminal: terminal) else {
                    throw MCPFailure(L("command.declined"))
                }
                preference = try updateNotificationRecipient(peer, enabled: enabled)
            }
            guard preference.delivery != .unavailable else { throw MCPFailure("Device not found in Access Permissions.") }
            let status = "\(label)  notifications: \(preference.flag)  delivery: \(preference.delivery.rawValue)"
            guard preference.delivery == .push else { return status }
            return status + (preference.previewRegistered ? "  preview-key: registered" : "  preview-key: missing")
                + (preference.supportsActions ? "  destinations: supported" : "  destinations: terminal-only")
        }
        let shell = try commandTerminal(tab: request["tab"], terminal: terminal)
        if let enabled { shell.notificationsEnabled = enabled }
        return "Tab \(shell.number)  notifications: \(shell.notificationsEnabled ? "on" : "off")"
    }
}
