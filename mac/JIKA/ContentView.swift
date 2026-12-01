import SwiftUI

enum MacDestination: Hashable {
    case permissions, inviteGuest, connectGuest, device(String), guest(UUID), incomingPush(String)
}

@MainActor
final class MacWorkspaceNavigation: ObservableObject {
    @Published var page: MacWorkspacePage = .home
    @Published var preferences: MacPreferencesSection = .terminal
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
    @ObservedObject var cloudInvitationInbox: CloudInvitationInbox
    @ObservedObject var model: SessionModel
    @ObservedObject var connections: MacConnections
    @ObservedObject var guestReception: MacGuestReception
    @ObservedObject var navigation: MacWorkspaceNavigation
    @ObservedObject private var terminalWorkspace: TerminalWorkspace
    let terminalProfiles: TerminalProfileStore?
    let openTerminal: (SessionModel, String) -> Void

    init(cloudInvitationInbox: CloudInvitationInbox, model: SessionModel, connections: MacConnections,
         guestReception: MacGuestReception, navigation: MacWorkspaceNavigation,
         terminalProfiles: TerminalProfileStore? = nil, openTerminal: @escaping (SessionModel, String) -> Void) {
        self.cloudInvitationInbox = cloudInvitationInbox
        self.model = model
        self.connections = connections
        self.guestReception = guestReception
        self.navigation = navigation
        self.terminalWorkspace = connections.terminalWorkspace
        self.terminalProfiles = terminalProfiles
        self.openTerminal = openTerminal
    }

    private var destination: MacDestination {
        get { navigation.destination }
        nonmutating set { navigation.destination = newValue }
    }

    @State private var showingCloudInvitation = false
    @State private var expanded: String?
    @State private var addingMac = false
    @State private var sharedRegistration: OutgoingConnections.Target?

    private var targets: [OutgoingConnections.Target] {
        connections.registered.visibleTargets
    }

    private var connectedGuests: [OutgoingGuest] { connections.guests.sessions.filter { $0.phase == .connected } }

    var body: some View {
        VStack(spacing: 0) {
            MacWorkspaceBar(workspace: terminalWorkspace, page: navigation.page,
                            openHome: { navigation.page = .home },
                            openSettings: { navigation.showPreferences(navigation.preferences) },
                            openTab: { id in
                                terminalWorkspace.selectTab(id)
                                navigation.page = .terminal
                            }, newTab: {
                                terminalWorkspace.openLocal()
                                navigation.page = .terminal
                            }) {
                MacConnectedDeviceBadge(model: model, guests: guestReception,
                                        openPermissions: navigation.showPermissions)
            }
            ZStack {
                // Keep terminal renderers and their scrollback attached while browsing home or settings.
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
        }
        .ignoresSafeArea(.container, edges: .top)
        .tint(JIKAStyle.accent)
        .background(alignment: .bottomTrailing) {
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
        .sheet(isPresented: Binding(get: { model.personalPairing != nil }, set: { presented in
            if !presented, model.personalPairing != nil { model.cancelPersonalPairing() }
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
        .sheet(isPresented: $addingMac) { MacOutgoingRegistrationSheet(model: model) { addingMac = false } }
        .sheet(item: $sharedRegistration) { target in
            VStack(alignment: .leading, spacing: 14) {
                Text(.devicePairNamed(target.name)).font(.title3.bold())
                CloudKeyExchangeControls(model: model, expectedPeer: target.id)
                    .disabled(model.cloudSharingBusy)
                if let message = model.cloudSharingStatus { Text(message).font(.callout) }
                if let message = model.error { Text(message).foregroundStyle(JIKAStyle.danger) }
                Button("action.close") { sharedRegistration = nil }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            .onChange(of: model.registeredPeerFingerprints.contains(target.id)) { _, registered in
                if registered { sharedRegistration = nil }
            }
        }
        .onChange(of: terminalWorkspace.hasTabs) { _, hasTabs in
            if !hasTabs && navigation.page == .terminal { navigation.page = .home }
        }
        .onChange(of: cloudInvitationInbox.invitations.first?.id, initial: true) { _, id in
            if id != nil { showingCloudInvitation = true }
        }
        .sheet(isPresented: $showingCloudInvitation) {
            VStack(alignment: .trailing) {
                Form { CloudSharingSection(model: model) }
                    .formStyle(.grouped)
                Button("action.close") { showingCloudInvitation = false }
                    .keyboardShortcut(.cancelAction).padding([.trailing, .bottom], 16)
            }
            .frame(width: 460, height: 310)
        }
        .onChange(of: targets.map(\.id)) { _, ids in
            if case let .device(id) = destination, !ids.contains(id) { destination = .permissions }
        }
        .onChange(of: connectedGuests.map(\.id)) { _, ids in
            if case let .guest(id) = destination, !ids.contains(id) { destination = .connectGuest }
        }
        .modifier(CloudInvitationReceiver(model: model, cloudInvitationInbox: cloudInvitationInbox))
    }

    private var home: some View {
        GeometryReader { area in
            if area.size.width >= 600 {
                HStack(spacing: 0) {
                    sidebar.frame(width: min(236, max(180, area.size.width * 0.24)))
                    Divider()
                    workspace.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Menu {
                            sidebarItems
                        } label: { Label("keyboard.navigation", systemImage: "sidebar.left") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        Spacer()
                        identity
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 12)
                    .frame(minHeight: 46)
                    .background(JIKAStyle.sidebar)
                    Divider()
                    workspace
                }
            }
        }
        .background(JIKAStyle.canvas)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    sidebarHeading(L("screen.share.this.mac"))
                    sidebarRow(L("permissions.title"), icon: "checkmark.shield", route: .permissions,
                               count: model.deviceListPeople.reduce(0) { $0 + $1.devices.count } + guestReception.connected.count)
                    sidebarRow(L("guest.invite.action"), icon: "person.badge.plus", route: .inviteGuest)
                    HStack {
                        sidebarHeading(L("connection.connect.other.mac"))
                        Spacer()
                        Button { connections.registered.refresh() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.plain).foregroundStyle(JIKAStyle.muted)
                            .accessibilityLabel("device.refresh").accessibilityIdentifier("pair.personal.refresh")
                    }
                    .padding(.top, 12)
                    ForEach(targets) { target in
                        let state = OutgoingDeviceState(model: connections.registered.link(for: target.id)?.model,
                                                            registered: target.registered)
                        sidebarRow(target.name, icon: "laptopcomputer", route: .device(target.id),
                                   indicator: state == .connected ? JIKAStyle.accent :
                                       state == .working ? JIKAStyle.warning : JIKAStyle.muted.opacity(0.45))
                            .accessibilityValue(state.title)
                            .accessibilityIdentifier("mac.connect.device")
                    }
                    ForEach(connectedGuests) { guest in
                        sidebarRow(guest.name, icon: guest.method.symbol, route: .guest(guest.id), indicator: JIKAStyle.accent)
                            .accessibilityIdentifier(guest.method.connectedID)
                    }
                    addMacButton
                    sidebarRow(L("guest.connect.action"), icon: "person", route: .connectGuest, secondary: true)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            Divider()
            identity
                .help(DeviceDisplayName.current)
                .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .background(JIKAStyle.sidebar)
    }

    private var identity: some View {
        HStack(spacing: 8) {
            JIKABrandBadge(size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: DeviceDisplayName.current)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(JIKAStyle.ink)
                #if DEBUG
                Text(verbatim: JIKABrand.name).font(.system(size: 11)).foregroundStyle(JIKAStyle.muted)
                #else
                Text("device.this.mac").font(.system(size: 11)).foregroundStyle(JIKAStyle.muted)
                #endif
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var sidebarItems: some View {
        Section("screen.share.this.mac") {
            Button("permissions.title") { destination = .permissions }
            Button("guest.invite.action") { destination = .inviteGuest }
        }
        Section("connection.connect.other.mac") {
            ForEach(targets) { target in
                Button(target.name) { destination = .device(target.id) }
            }
            ForEach(connectedGuests) { guest in Button(guest.name) { destination = .guest(guest.id) } }
            Button("pairing.add.mac") { addingMac = true }.disabled(!model.canSetUpPush)
            Button("device.refresh") { connections.registered.refresh() }
            Button("guest.connect.action") { destination = .connectGuest }
        }
    }

    private var addMacButton: some View {
        Button { addingMac = true } label: { sidebarLabel(L("pairing.add.mac"), icon: "plus", secondary: true) }
            .buttonStyle(.plain).disabled(!model.canSetUpPush)
            .accessibilityIdentifier("mac.connect.device.add")
    }

    private func sidebarHeading(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(JIKAStyle.muted)
            .padding(.leading, 10).padding(.vertical, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func sidebarRow(_ title: String, icon: String, route: MacDestination,
                            indicator: Color? = nil, count: Int? = nil, secondary: Bool = false) -> some View {
        Button { destination = route } label: {
            sidebarLabel(title, icon: icon, indicator: indicator, count: count,
                         selected: destination == route, secondary: secondary)
                .background(destination == route ? JIKAStyle.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(destination == route ? .isSelected : [])
    }

    private func sidebarLabel(_ title: String, icon: String, indicator: Color? = nil, count: Int? = nil,
                              selected: Bool = false, secondary: Bool = false) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 15)).frame(width: 17)
                .foregroundStyle(selected ? JIKAStyle.accentText : JIKAStyle.muted)
            Text(verbatim: title).fontWeight(selected ? .semibold : .regular).lineLimit(2)
                .foregroundStyle(selected ? JIKAStyle.accentText : (secondary ? JIKAStyle.muted : JIKAStyle.ink))
            Spacer(minLength: 0)
            if let indicator { Circle().fill(indicator).frame(width: 6, height: 6) }
            if let count { Text(verbatim: String(count)).font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted) }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10).frame(minHeight: 30).contentShape(Rectangle())
    }

    @ViewBuilder private var workspace: some View {
        switch destination {
        case .permissions:
            MacReceiveTab(model: model, connections: connections, guests: guestReception,
                          openTerminal: openTerminal, expanded: $expanded)
        case .incomingPush(let signal):
            MacConnectionRequestReview(model: model, signal: signal, openPermissions: navigation.showPermissions)
        case .inviteGuest:
            MacGuestReceptionSection(reception: guestReception, setup: model) { entry in
                expanded = entry.rowID
                destination = .permissions
            }
        case .connectGuest:
            MacConnectTab(connections: connections) { destination = .guest($0.id) }
        case .guest(let id):
            if let guest = connections.guests.sessions.first(where: { $0.id == id }) {
                MacGuestDetail(guest: guest, workspace: terminalWorkspace, peerWindows: connections.peerWindows, close: { destination = .connectGuest },
                               openTerminal: openTerminal)
                    .id(guest.id)
            }
        case .device(let id):
            if let target = targets.first(where: { $0.id == id }) {
                Group {
                    if let link = connections.registered.link(for: id),
                       link.model.phase != .ended && (link.model.phase != .idle || link.model.cloudBusy || link.model.pushBusy || link.model.error != nil || connections.registered.startingLocalRoute(id) != nil) {
                        MacRegisteredDetail(link: link, model: link.model, workspace: terminalWorkspace,
                                            peerWindows: connections.peerWindows, startingLocalRoute: connections.registered.startingLocalRoute(id),
                                            close: { destination = .permissions }, openTerminal: openTerminal,
                                            disconnect: { await connections.registered.disconnect(id) })
                    } else {
                        connectionPrompt(target)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .id(id)
            }
        }
    }

    private func connectionPrompt(_ target: OutgoingConnections.Target) -> some View {
        let hasPush = model.canConnectUsingPush(to: target.id)
        return VStack(alignment: .leading, spacing: 16) {
            Label(target.name, systemImage: "laptopcomputer").font(.title2.bold()).foregroundStyle(JIKAStyle.ink)
            if target.registered {
                Text("connection.state.disconnected").font(.callout).foregroundStyle(JIKAStyle.muted)
                Button("connection.connect") {
                    connections.registered.connect(to: target.id)
                }
                .buttonStyle(JIKAPrimaryButtonStyle())
                .disabled(!hasPush && !target.canConnectUsingCloud && connections.registered.availableLocalRoutes.isEmpty)
                if target.canConnectUsingCloud && hasPush {
                    if model.preferredOutgoingSignaling(for: target.id) == .push {
                        Button("cloud.connect.action") { connections.registered.connectUsingCloud(to: target.id) }
                    } else {
                        Button("connection.push.connect") { connections.registered.connectUsingPush(to: target.id) }
                    }
                }
            } else {
                Button("pairing.confirm.action") {
                    Task { if await connections.registered.register(target) == .shared { sharedRegistration = target } }
                }
                .buttonStyle(JIKAPrimaryButtonStyle()).disabled(!connections.registered.canRegister)
            }
            if let reason = connections.registered.link(for: target.id)?.model.error ?? model.error {
                Text(reason).font(.callout).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
