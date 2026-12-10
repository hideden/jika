import Combine
import SwiftUI

@MainActor
final class MacConnections: ObservableObject {
    let registered: OutgoingConnections
    let terminalWorkspace: TerminalWorkspace
    let guests: OutgoingGuests
    private var subscriptions: Set<AnyCancellable> = []

    struct PermissionDevice: Identifiable {
        let device: TerminalPerson.Device
        let person: TerminalPerson
        let name: String
        let symbol: String
        var id: String { device.id }

        func matches(_ query: String) -> Bool {
            query.isEmpty || name.localizedStandardContains(query) ||
                person.name.localizedStandardContains(query) || id.localizedStandardContains(query)
        }
    }

    /// One line of the menu bar list: a device that is connected right now and what it is using.
    struct ActiveConnection: Identifiable, Equatable {
        enum Source: Hashable {
            case registered(String)
            case link(String)
            case receivedGuest(Int)
            case joinedGuest(UUID)
        }

        enum Use: Equatable {
            case terminal, screenControl, screenView
            case tool(MacPeerToolTab.Kind)

            var title: String {
                switch self {
                case .terminal: L("terminal.title")
                case .screenControl: L("menu.status.screen.controlling")
                case .screenView: L("menu.status.screen.viewing")
                case .tool(let kind): kind.title
                }
            }
        }

        let id: Source
        /// The device is using this Mac, rather than this Mac using the device.
        let incoming: Bool
        let name: String
        let symbol: String
        var uses: [Use] = []

        var usage: String { uses.map(\.title).joined(separator: " · ") }
    }

    var pairedMacs: [OutgoingConnections.Target] { registered.pairedMacs }

    /// The connections that light the menu bar icon, devices using this Mac first.
    func activeConnections(reception: MacGuestReception) -> [ActiveConnection] {
        let setup = registered.setup
        var incoming: [ActiveConnection] = [], outgoing: [ActiveConnection] = []
        var listed = Set<ActiveConnection.ID>()
        func add(_ connection: ActiveConnection) {
            guard listed.insert(connection.id).inserted else { return }
            if connection.incoming { incoming.append(connection) } else { outgoing.append(connection) }
        }
        for session in [setup] + setup.incomingRegisteredSessions where session.phase == .connected {
            guard let fingerprint = session.registeredScreenPeer ?? session.peerFingerprint else { continue }
            let known = setup.personalDevices.first { $0.id == fingerprint }
            let device = setup.terminalPeople.lazy.compactMap { $0.devices.first { $0.id == fingerprint } }.first
            let name = session.peerDisplayName ?? known?.name ?? device?.displayName
                ?? L(.deviceGeneratedName(String(fingerprint.prefix(8))))
            let toThisMac = !session.isConnectingToPeer
            add(ActiveConnection(id: .registered(fingerprint), incoming: toThisMac, name: name,
                                 symbol: symbol(for: fingerprint, unknown: "display.2"),
                                 uses: toThisMac ? hostUses(of: session) : viewerUses(on: session)))
        }
        for entry in reception.connected {
            add(ActiveConnection(id: .receivedGuest(entry.id), incoming: entry.model.isHost, name: entry.name,
                                 symbol: "person", uses: uses(of: entry.model)))
        }
        for link in registered.links where link.model.phase == .connected {
            add(ActiveConnection(id: .link(link.id), incoming: false, name: link.name,
                                 symbol: symbol(for: link.id, unknown: "laptopcomputer"), uses: viewerUses(on: link.model)))
        }
        for guest in guests.sessions where guest.phase == .connected {
            add(ActiveConnection(id: .joinedGuest(guest.id), incoming: guest.model.isHost, name: guest.name,
                                 symbol: "person", uses: uses(of: guest.model)))
        }
        return incoming + outgoing
    }

    func disconnect(_ id: ActiveConnection.ID, reception: MacGuestReception) async {
        switch id {
        case .registered(let fingerprint): await registered.setup.disconnectRegisteredDevice(fingerprint)
        case .link(let fingerprint): await registered.disconnect(fingerprint)
        case .receivedGuest(let number):
            if let entry = reception.entries.first(where: { $0.id == number }) { reception.remove(entry) }
        case .joinedGuest(let guest): guests.sessions.first(where: { $0.id == guest })?.model.stop()
        }
    }

    func disconnectAll(reception: MacGuestReception) async {
        for connection in activeConnections(reception: reception) {
            await disconnect(connection.id, reception: reception)
        }
    }

    private func symbol(for fingerprint: String, unknown: String) -> String {
        registered.setup.personalDevices.first { $0.id == fingerprint }
            .map { $0.kind == .mac ? "laptopcomputer" : "iphone" } ?? unknown
    }

    /// What a registered device that connected to this Mac is using here.
    private func hostUses(of session: SessionModel) -> [ActiveConnection.Use] {
        var uses: [ActiveConnection.Use] = []
        if let screen = session.registeredScreen, screen.isHost, screen.isSharing {
            uses.append(screen.permitsRemoteControl ? .screenControl : .screenView)
        }
        if session.remoteTerminalAttached { uses.append(.terminal) }
        return uses
    }

    private func uses(of guest: GuestConnectionModel) -> [ActiveConnection.Use] {
        guard guest.isHost else { return guest.terminalSession.map { viewerUses(on: $0) } ?? [] }
        var uses: [ActiveConnection.Use] = []
        if guest.isSharing { uses.append(guest.permitsRemoteControl ? .screenControl : .screenView) }
        if guest.terminalSession?.remoteTerminalAttached == true { uses.append(.terminal) }
        return uses
    }

    /// What this Mac has open on a device it connected to.
    private func viewerUses(on session: SessionModel) -> [ActiveConnection.Use] {
        let open = terminalWorkspace.openTools(on: session)
        return (open.terminal ? [.terminal] : []) + open.tools.map(ActiveConnection.Use.tool)
    }

    var permissionDevices: [PermissionDevice] {
        let model = registered.setup
        return model.deviceListPeople.flatMap { person in
            person.devices.map { device in
                let known = model.personalDevices.first { $0.id == device.id }
                let symbol = known.map { $0.kind == .mac ? "laptopcomputer" : "iphone" } ?? "display.2"
                return PermissionDevice(device: device, person: person,
                                        name: displayName(for: device, knownName: known?.name), symbol: symbol)
            }
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func displayName(for device: TerminalPerson.Device, knownName: String?) -> String {
        let model = registered.setup
        let incoming = model.incomingRegisteredSession(for: device.id) ?? model
        if incoming.registeredScreenPeer == device.id, let name = incoming.peerDisplayName { return name }
        if let outgoing = registered.link(for: device.id)?.model,
           outgoing.phase == .connected, let name = outgoing.peerDisplayName { return name }
        return knownName ?? device.displayName
    }

    init(setup: SessionModel, terminalWorkspace: TerminalWorkspace? = nil) {
        guests = OutgoingGuests(preferences: setup.cloudPreferences)
        registered = OutgoingConnections(setup: setup)
        self.terminalWorkspace = terminalWorkspace ?? TerminalWorkspace(model: setup)
        registered.onWorkspaceTerminalEvent = { [weak terminalWorkspace = self.terminalWorkspace, weak registered] link, event in
            switch event {
            case .interrupted:
                let replaced = link.model.offerID
                terminalWorkspace?.suspendTerminal(on: link.model) { shell in
                    registered?.reconnectWorkspaceTerminal(on: link, replacing: replaced, shell: shell)
                }
            case .ended:
                terminalWorkspace?.endTerminalRecovery(on: link.model)
            }
        }
        for publisher in [registered.objectWillChange, guests.objectWillChange] {
            publisher.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
    }
}

@MainActor
struct MacConnectionTransports: View {
    @ObservedObject var connections: MacConnections

    var body: some View {
        ZStack {
            ForEach(connections.registered.links) { link in
                TransportView(transport: link.model.transport)
                    .id(ObjectIdentifier(link.model.transport))
            }
            ForEach(connections.guests.sessions) { guest in
                TransportView(transport: guest.model.transport)
            }
        }
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
extension OutgoingConnections {
    var pairedMacs: [Target] {
        targets.filter { target in
            guard target.registered else { return false }
            if let device = setup.personalDevices.first(where: { $0.id == target.id }) { return device.kind == .mac }
            return !setup.hasIncomingOnlyRegistration(for: target.id)
        }
    }
}
