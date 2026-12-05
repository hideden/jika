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

    var pairedMacs: [OutgoingConnections.Target] { registered.pairedMacs }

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
