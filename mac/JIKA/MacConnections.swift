import Combine
import SwiftUI

@MainActor
final class MacConnections: ObservableObject {
    let registered: OutgoingConnections
    let terminalWorkspace: TerminalWorkspace
    let guests = OutgoingGuests()
    let screenWindows = MacPeerScreenWindows()
    private var subscriptions: Set<AnyCancellable> = []

    init(setup: SessionModel, terminalWorkspace: TerminalWorkspace? = nil) {
        registered = OutgoingConnections(setup: setup)
        self.terminalWorkspace = terminalWorkspace ?? TerminalWorkspace(model: setup)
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
