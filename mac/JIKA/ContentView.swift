import SwiftUI

enum MacDestination: Hashable {
    case permissions, permissionDevice(String), incomingPush(String)
    case macConnections, pairedMacs, device(String)
    case inviteGuest, guestInvitation(GuestExchangeMethod), connectGuest, guest(UUID)
}

@MainActor
final class MacWorkspaceNavigation: ObservableObject {
    @Published var page: MacWorkspacePage = .home
    @Published var commandPairing: UUID?
    @Published var joiningGuest: OutgoingGuest?
    @Published var preferences: MacPreferencesSection = .connection
    @Published fileprivate(set) var destination: MacDestination = .permissions

    private var beforePreferences: MacWorkspacePage = .home

    func closePreferences(hasShells: Bool) {
        page = beforePreferences == .terminal && !hasShells ? .home : beforePreferences
    }

    func showPreferences(_ section: MacPreferencesSection) {
        if page != .settings { beforePreferences = page }
        preferences = section
        page = .settings
    }

    func showPermissions() { show(.permissions) }

    func show(_ destination: MacDestination) {
        self.destination = destination
        page = .home
    }
}

@MainActor
struct MacUnifiedView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var connections: MacConnections
    @ObservedObject var guestReception: MacGuestReception
    @ObservedObject var navigation: MacWorkspaceNavigation
    @ObservedObject private var terminalWorkspace: TerminalWorkspace
    @AppStorage(MacWorkspaceTabLayout.key) private var tabLayout = MacWorkspaceTabLayout.top
    let terminalProfiles: TerminalProfileStore?
    let openTerminal: (SessionModel, String) -> Void

    init(model: SessionModel, connections: MacConnections,
         guestReception: MacGuestReception, navigation: MacWorkspaceNavigation,
         workspace: TerminalWorkspace? = nil, terminalProfiles: TerminalProfileStore? = nil, openTerminal: @escaping (SessionModel, String) -> Void) {
        self.model = model
        self.connections = connections
        self.guestReception = guestReception
        self.navigation = navigation
        self.terminalWorkspace = workspace ?? connections.terminalWorkspace
        self.terminalProfiles = terminalProfiles
        self.openTerminal = openTerminal
    }

    private var hostsTransports: Bool { terminalWorkspace === connections.terminalWorkspace }

    private var destination: MacDestination {
        get { navigation.destination }
        nonmutating set { navigation.destination = newValue }
    }

    @State private var deviceList: MacDestination = .macConnections
    @State private var expanded: String?
    @State private var registration: MacRegistrationSheet?
    private var joiningGuest: OutgoingGuest? {
        get { navigation.joiningGuest }
        nonmutating set { navigation.joiningGuest = newValue }
    }
    @State private var guestError: String?

    private var targets: [OutgoingConnections.Target] {
        connections.registered.targets
    }

    private var connectedGuests: [OutgoingGuest] { connections.guests.sessions.filter { $0.phase == .connected } }
    private var guestEnabled: Bool { ConnectionRoute.guest.isEnabled(in: model.cloudPreferences) }
    private var remotePeers: [TerminalWorkspace.RemotePeer] {
        connections.registered.links.map { .init(session: $0.model, name: $0.name) } +
            connectedGuests.compactMap { guest in
                guest.model.terminalSession.map { .init(session: $0, name: guest.name, guest: guest.model) }
            }
    }

    private var openWorkspaceTab: (UUID) -> Void {
        { [weak terminalWorkspace, weak navigation] id in
            guard let terminalWorkspace, let navigation else { return }
            terminalWorkspace.selectTab(id)
            navigation.page = .terminal
        }
    }

    private func openLocalTab() {
        terminalWorkspace.openLocal()
        navigation.page = .terminal
    }

    var body: some View {
        let showsSidebar = tabLayout == .sidebar && terminalWorkspace.hasTabs
        let openHome = { navigation.page = .home }
        let openSettings = { navigation.showPreferences(navigation.preferences) }
        VStack(spacing: 0) {
            MacWorkspaceBar(workspace: terminalWorkspace, page: navigation.page, showsSidebar: showsSidebar,
                            openHome: openHome, openSettings: openSettings,
                            openTab: openWorkspaceTab, newTab: openLocalTab) {
                MacConnectedDeviceBadge(model: model, guests: guestReception,
                                        openPermissions: navigation.showPermissions)
            }
            GeometryReader { area in
                HStack(spacing: 0) {
                    if showsSidebar {
                        MacWorkspaceSidebar(workspace: terminalWorkspace, page: navigation.page,
                                            availableWidth: area.size.width, openHome: openHome, openSettings: openSettings,
                                            openTab: openWorkspaceTab, newTab: openLocalTab)
                    }
                    workspaceContent
                }
                .overlay(alignment: .topTrailing) {
                    if hostsTransports { MacTerminalNotificationBanner(notices: .shared) }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .tint(JIKAStyle.accent)
        .background(alignment: .bottomTrailing) {
            if hostsTransports {
                ZStack {
                    TransportView(transport: model.transport)
                    ForEach(model.incomingRegisteredSessions, id: \.transport) { session in
                        TransportView(transport: session.transport).id(ObjectIdentifier(session.transport))
                    }
                    MacConnectionTransports(connections: connections)
                    MacReceivingGuestTransports(reception: guestReception)
                }
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .sheet(isPresented: Binding(get: { hostsTransports && model.personalPairing != nil }, set: { presented in
            if !presented, hostsTransports, model.personalPairing != nil { model.cancelPersonalPairing() }
        })) {
            if let prompt = model.personalPairing {
                VStack(alignment: .leading, spacing: 16) {
                    Text(prompt.comparisonCode == nil ? L("pairing.device.action") : L("exchange.codes.compare"))
                        .font(.title3.weight(.semibold))
                    PersonalPairingConfirmation(model: model, prompt: prompt)
                }
                .padding(20).frame(width: 440).background(JIKAStyle.surface)
            }
        }
        .sheet(item: $registration, onDismiss: model.cancelKeyRegistration) { sheet in
            switch sheet {
            case .share(let method):
                MacDeviceRegistrationSheet(model: model, initialMethod: method, openPermissions: { id in
                    registration = nil
                    destination = connections.permissionDevices.contains { $0.id == id } ? .permissionDevice(id) : .permissions
                }, unregister: { id in
                    registration = nil
                    Task {
                        await model.unregisterDevice(id)
                        await connections.registered.disconnect(id)
                    }
                })
            case .connect(let method):
                MacOutgoingRegistrationSheet(model: model, initialMethod: method) { registration = nil }
            }
        }
        .sheet(isPresented: Binding(get: {
            hostsTransports && navigation.commandPairing == model.registrationGeneration && model.registrationFingerprintCheck != nil
        }, set: { presented in
            if !presented, navigation.commandPairing == model.registrationGeneration, model.registrationFingerprintCheck != nil {
                model.cancelKeyRegistration()
            }
        })) {
            RegistrationFingerprintConfirmation(model: model, onCancel: { navigation.commandPairing = nil })
                .padding(20).frame(width: 440)
        }
        .sheet(item: $navigation.joiningGuest, onDismiss: connections.guests.releaseUnused) { guest in
            GuestConnectionView(hosting: false, stunURL: guest.stunURL, method: guest.method, retainedModel: guest.model)
                .onReceive(guest.model.$phase.removeDuplicates()) { phase in
                    if phase == .connected {
                        joiningGuest = nil
                        destination = .guest(guest.id)
                    } else if phase == .ended && !guest.method.isEnabled(in: model.cloudPreferences) {
                        joiningGuest = nil
                    }
                }
        }
        .alert("guest.connection.start.failed", isPresented: Binding(get: { guestError != nil }, set: { if !$0 { guestError = nil } })) {
            Button("action.close", role: .cancel) {}
        } message: { Text(verbatim: guestError ?? "") }
        .task(id: remotePeers) { terminalWorkspace.setRemotePeers(remotePeers) }
        .alert("terminal.tab.action.failed", isPresented: Binding(
            get: { terminalWorkspace.tabCreationError != nil },
            set: { if !$0 { terminalWorkspace.tabCreationError = nil } }
        ), presenting: terminalWorkspace.tabCreationError) { _ in
            Button("action.close", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
        .onChange(of: terminalWorkspace.hasTabs) { _, hasTabs in
            if !hasTabs && navigation.page == .terminal { navigation.page = .home }
        }
        .onChange(of: model.deviceListPeople.flatMap { $0.devices.map(\.id) } + guestReception.connected.map(\.rowID)) { _, ids in
            if case let .permissionDevice(id) = destination, !ids.contains(id) { destination = .permissions }
        }
        .onChange(of: targets.map(\.id)) { _, ids in
            if case let .device(id) = destination, !ids.contains(id) { destination = deviceList }
        }
        .onChange(of: connectedGuests.map(\.id)) { _, ids in
            if case let .guest(id) = destination, !ids.contains(id) { destination = .macConnections }
        }
        .onChange(of: guestEnabled) { _, enabled in
            guard !enabled else { return }
            joiningGuest = nil
            switch destination {
            case .inviteGuest, .guestInvitation: destination = .permissions
            case .connectGuest, .guest: destination = .macConnections
            default: break
            }
        }
        .onChange(of: ConnectionRoute.apns.isEnabled(in: model.cloudPreferences)) { _, enabled in
            if !enabled {
                registration = nil
                if case let .guestInvitation(method) = destination, method != .manual { destination = .inviteGuest }
                if let joiningGuest, joiningGuest.method != .manual { self.joiningGuest = nil }
                if case .incomingPush = destination { destination = .permissions }
            }
        }
    }

    // Keep the same mount points across layout changes, home and settings so
    // renderers, scrollback and remote tool state stay with their tabs.
    private var workspaceContent: some View {
        ZStack {
            TerminalWorkspaceView(workspace: terminalWorkspace, isVisible: navigation.page == .terminal,
                                  profiles: terminalProfiles)
                .opacity(navigation.page == .terminal ? 1 : 0)
                .allowsHitTesting(navigation.page == .terminal)
                .accessibilityHidden(navigation.page != .terminal)
            switch navigation.page {
            case .home: home
            case .settings: MacPreferencesView(section: $navigation.preferences, connections: connections.registered)
            case .terminal: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var home: some View {
        GeometryReader { area in
            let wide = area.size.width >= 600
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                MacHomeSidebar(compact: !wide, devices: connections.permissionDevices,
                               pairedMacs: connections.pairedMacs,
                               liveDevices: Set(connections.permissionDevices.map(\.id).filter { isLive($0) }),
                               liveMacs: Set(connections.pairedMacs.map(\.id).filter { isLive($0) }),
                               incomingGuests: guestReception.connected,
                               outgoingGuests: connectedGuests,
                               guestMethods: GuestExchangeMethod.allCases.filter { $0.isEnabled(in: model.cloudPreferences) },
                               canRegister: model.canUseRegistrationInvite, registrationBlocker: MacRegistrationBlocker(model),
                               openConnectionSettings: openConnectionSettings,
                               destination: Binding(get: { destination }, set: { route in
                                   if case .device = route { deviceList = .pairedMacs }
                                   destination = route
                               }),
                               register: { registration = $0 }, joinGuest: joinGuest)
                    .frame(width: wide ? min(258, max(198, area.size.width * 0.26)) : nil)
                Divider()
                workspace.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(JIKAStyle.canvas)
    }

    /// A registered device is live while it is connected in either direction.
    private func isLive(_ id: String) -> Bool {
        let incoming = model.incomingRegisteredSession(for: id) ?? (model.registeredScreenPeer == id ? model : nil)
        if incoming?.registeredScreenPeer == id { return true }
        return connections.registered.link(for: id)?.model.phase == .connected
    }

    private func joinGuest(_ method: GuestExchangeMethod) {
        do {
            joiningGuest = try connections.guests.open(method, stunURL: model.configuredSTUN)
            destination = .connectGuest
        } catch {
            guestError = error.localizedDescription
        }
    }

    @ViewBuilder private var workspace: some View {
        switch destination {
        case .permissions:
            permissions()
        case .permissionDevice(let id):
            detail(returnTo: .permissions) { permissions(focusedID: id).id(id) }
        case .incomingPush(let signal):
            MacConnectionRequestReview(model: model, signal: signal, openPermissions: navigation.showPermissions)
        case .inviteGuest:
            invitation()
        case .guestInvitation(let method):
            invitation(method: method).id(method)
        case .macConnections:
            MacOutgoingDeviceList(connections: connections, open: { deviceList = .macConnections; destination = $0 },
                                  addMac: { registration = .connect(nil) },
                                  openConnectionSettings: openConnectionSettings)
        case .pairedMacs:
            MacPairedDeviceList(connections: connections.registered) { id in
                deviceList = .pairedMacs
                destination = .device(id)
            }
        case .connectGuest:
            detail(returnTo: .macConnections) { MacConnectTab(connections: connections, open: joinGuest) }
        case .guest(let id):
            if let guest = connections.guests.sessions.first(where: { $0.id == id }) {
                detail(returnTo: .macConnections) {
                    MacGuestDetail(guest: guest, workspace: terminalWorkspace, showWorkspace: { navigation.page = .terminal },
                                   close: { destination = .macConnections }, openTerminal: openTerminal)
                }
                .id(guest.id)
            }
        case .device(let id):
            if let target = targets.first(where: { $0.id == id }) {
                let controls = MCPPeer.pairedMacs(in: connections.registered).first { $0.id == id }.map {
                    MCPDeviceControls(peer: $0, connections: connections.registered)
                }
                detail(returnTo: deviceList) {
                    if let link = connections.registered.link(for: id),
                       connections.registered.isStartingConnection(to: id) ||
                       (link.model.phase != .ended && (link.model.phase != .idle || link.model.cloudBusy || link.model.pushBusy || link.model.error != nil)) {
                        MacRegisteredDetail(link: link, model: link.model, connections: connections.registered, mcpControls: controls, workspace: terminalWorkspace,
                                            showWorkspace: { navigation.page = .terminal }, startingLocalRoute: connections.registered.startingLocalRoute(id),
                                            openTerminal: openTerminal,
                                            disconnect: { await connections.registered.disconnect(id) },
                                            canRetry: connections.registered.canConnect(to: id),
                                            retry: { connections.registered.connect(to: id) },
                                            starting: connections.registered.isStartingConnection(to: id))
                    } else {
                        connectionPrompt(target, mcpControls: controls)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .id(id)
            }
        }
    }

    private func permissions(focusedID: String? = nil) -> some View {
        MacReceiveTab(model: model, connections: connections, guests: guestReception,
                      focusedID: focusedID, openDevice: { destination = .permissionDevice($0) },
                      addDevice: { registration = .share($0) },
                      openConnectionSettings: openConnectionSettings,
                      expanded: $expanded)
    }

    private func openConnectionSettings() { navigation.showPreferences(.connection) }

    private func invitation(method: GuestExchangeMethod? = nil) -> some View {
        MacGuestReceptionSection(reception: guestReception, setup: model, initialMethod: method) { entry in
            destination = .permissionDevice(entry.rowID)
        }
    }

    private func detail<Content: View>(returnTo list: MacDestination, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { destination = list } label: {
                Label(list == .permissions ? L("permissions.title") : list == .pairedMacs ? L("pairing.paired") : L("connection.connect.other.mac"), systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(JIKAStyle.muted)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            content()
        }
    }

    private func connectionPrompt(_ target: OutgoingConnections.Target, mcpControls: MCPDeviceControls?) -> some View {
        let hasPush = model.canConnectUsingPush(to: target.id)
        let canConnect = connections.registered.canConnect(to: target.id)
        return MacPeerDetailPage(name: target.name, status: target.registered ? "connection.state.disconnected" : "connection.state.unregistered",
                                 showsConnectionCard: true) {
            if target.registered {
                Button {
                    connections.registered.connect(to: target.id)
                } label: {
                    Label("connection.connect.mac", systemImage: "link")
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(JIKAPrimaryButtonStyle())
                .disabled(!canConnect)
                .accessibilityIdentifier("peer.connect")

                if let server = model.signalEndpoint(for: target.id)?.host {
                    Label(server, systemImage: "server.rack")
                        .font(.caption).foregroundStyle(JIKAStyle.muted).textSelection(.enabled)
                    Button("signal.connect.action") { connections.registered.connectUsingServer(to: target.id) }
                        .accessibilityIdentifier("peer.connect.signaling")
                    if target.canConnectUsingCloud {
                        Button("cloud.connect.action") { connections.registered.connectUsingCloud(to: target.id) }
                    }
                    if hasPush {
                        Button("connection.push.connect") { connections.registered.connectUsingPush(to: target.id) }
                    }
                } else if target.canConnectUsingCloud && hasPush {
                    if model.preferredOutgoingSignaling(for: target.id) == .push {
                        Button("cloud.connect.action") { connections.registered.connectUsingCloud(to: target.id) }
                    } else {
                        Button("connection.push.connect") { connections.registered.connectUsingPush(to: target.id) }
                    }
                }
            } else {
                Button {
                    Task { await connections.registered.register(target) }
                } label: {
                    Label("pairing.confirm.action", systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(JIKAPrimaryButtonStyle()).disabled(!connections.registered.canRegister)
            }
            if let reason = connections.registered.link(for: target.id)?.model.error ?? model.error {
                Label(reason, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            } else if target.registered && !canConnect {
                Text("connection.route.none").font(.callout).foregroundStyle(JIKAStyle.muted)
            }
        } content: {
            mcpControls
            if target.registered { PeerConnectionRoutes(connections: connections.registered, fingerprint: target.id) }
        }
    }
}
