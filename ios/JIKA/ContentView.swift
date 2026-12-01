import SwiftUI

@MainActor
struct ContentView: View {
    @EnvironmentObject private var sceneDelegate: JIKAWindowSceneDelegate
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var connections: OutgoingConnections
    let lifecycle: PhoneConnectionLifecycle
    @StateObject private var guests = OutgoingGuests()
    @State private var path: [Destination] = []

    private enum Destination: Hashable {
        case settings
        case peer(String, PhonePeerTool?)
        case guest(UUID, PhonePeerTool?)
    }

    var body: some View {
        PhoneExchangeContent(connections: connections, guests: guests) { openGuestExchange, registerMac in
            NavigationStack(path: $path) {
                PhoneDeviceHome(connections: connections, guests: guests, addMac: registerMac,
                                openGuestExchange: openGuestExchange,
                                showPeer: { path.append(.peer($0, $1)) },
                                showGuest: { path.append(.guest($0, $1)) })
                .phoneHomeHeader { path.append(.settings) }
                .navigationDestination(for: Destination.self) { destination in
                    switch destination {
                    case .settings:
                        PhoneSettings(connections: connections)
                    case .guest(let id, let tool):
                        if let guest = guests.sessions.first(where: { $0.id == id }) {
                            PhoneGuestPeerDetail(session: guest, initialTool: tool)
                        } else {
                            ContentUnavailableView("transport.connection.ended.status", systemImage: "network.slash")
                        }
                    case .peer(let id, let tool):
                        if let link = connections.link(for: id) {
                            PhonePeerDetail(name: link.name, model: link.model, initialTool: tool,
                                            startingLocalRoute: connections.startingLocalRoute(id), retry: {
                                connections.connect(to: id)
                            }) {
                                await connections.disconnect(id)
                            }
                        } else {
                            ContentUnavailableView("transport.connection.ended.status", systemImage: "network.slash")
                        }
                    }
                }
            }
        }
        .tint(JIKAStyle.accentText)
        .background(alignment: .bottomTrailing) {
            // Keep every peer's transport attached, including when a different peer's terminal is visible.
            ZStack {
                TransportView(transport: connections.setup.transport)
                ForEach(connections.links) { link in
                    TransportView(transport: link.model.transport)
                        .id(ObjectIdentifier(link.model.transport))
                }
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(CloudInvitationReceiver(model: connections.setup, cloudInvitationInbox: sceneDelegate.cloudInvitationInbox))
        .onAppear { lifecycle.observeGuests(guests) }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                GuestDiagnostics.record("viewer.app.active")
                connections.setup.startPersonalDiscovery(deviceName: DeviceDisplayName.current)
            } else if phase == .background {
                GuestDiagnostics.record("viewer.app.background")
                connections.setup.stopPersonalDiscovery()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: DeviceDisplayName.didChange)) { _ in
            if scenePhase == .active {
                connections.setup.startPersonalDiscovery(deviceName: DeviceDisplayName.current)
            }
        }
    }

}

@MainActor
private struct PhonePeerDetail: View {
    let name: String
    @ObservedObject var model: SessionModel
    let disconnect: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var tool: PhonePeerTool?
    @State private var displayedTerminalConnection: Date?
    @State private var displayedScreenConnection: Date?
    let retry: () -> Void
    let startingLocalRoute: LocalDirectRoute?

    init(name: String, model: SessionModel, initialTool: PhonePeerTool?, startingLocalRoute: LocalDirectRoute?, retry: @escaping () -> Void,
         disconnect: @escaping () async -> Void) {
        self.name = name
        self.model = model
        self.retry = retry
        self.startingLocalRoute = startingLocalRoute
        self.disconnect = disconnect
        _tool = State(initialValue: initialTool)
        _displayedTerminalConnection = State(initialValue: initialTool == .terminal ? model.connectedAt : nil)
        _displayedScreenConnection = State(initialValue: initialTool == .screen ? model.connectedAt : nil)
    }

    private var displayName: String { model.peerDisplayName ?? name }

    private var progressStatus: String {
        if model.usesLocalSignaling { return model.statusText }
        return (model.usesPushSignaling ? model.pushStatus : model.cloudStatus) ?? model.statusText
    }

    private var displayedProgress: ConnectionProgress? {
        if let progress = model.connectionProgress { return progress }
        guard let startingLocalRoute, model.phase == .idle else { return nil }
        return ConnectionProgress(method: .local(startingLocalRoute), usesSTUN: false, stage: .discovering)
    }

    private func show(_ next: PhonePeerTool?) {
        displayedTerminalConnection = next == .terminal ? model.connectedAt : nil
        displayedScreenConnection = next == .screen ? model.connectedAt : nil
        tool = next
    }

    private var presentedTool: Binding<PhonePeerTool?> {
        Binding(get: { tool }, set: { next in
            // UIKit also acknowledges a cover we already dismissed as the transport ended.
            if next != tool { show(next) }
        })
    }

    var body: some View {
        PhonePeerOverview {
            if model.phase == .connected {
                PhoneConnectedHeader(name: displayName, transport: model.transport)
                PhonePeerActions(model: model, files: model.files, browser: model.browser, screenThumbnail: model.screenThumbnail, screenAvailable: model.remoteScreenAvailable,
                                 screenID: "peer.screen.open", canControlScreen: model.registeredScreen?.canSendRemoteControl == true,
                                 showTerminal: { show(.terminal) },
                                 showScreen: { show(.screen) })
                ConnectionStatusSections(model: model, peerName: displayName, isVisible: tool == nil)
            } else if let error = model.error {
                VStack(spacing: 16) {
                    DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: displayName, state: .failed)
                    Text("connection.failed.title").font(.title3.bold())
                    if let reason = model.connectionRejectionReason {
                        Text(reason.localizedDescription)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("peer.connection.rejectionReason")
                    }
                    if model.phase == .idle || model.phase == .ended {
                        Button("action.try.again") { show(nil); retry() }.buttonStyle(JIKAPrimaryButtonStyle())
                    }
                    if model.connectionRejectionReason == nil {
                        DisclosureGroup("connection.technical.details") {
                            Text(error).font(.footnote.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
                .phoneCard()
            } else if let progress = displayedProgress {
                ConnectionProgressDiagram(progress: progress, peerName: displayName)
                    .accessibilityIdentifier("peer.connection.progress")
            } else {
                HStack(spacing: 12) {
                    if startingLocalRoute != nil || (model.phase != .ended && model.phase != .idle) { ProgressView() }
                    Text(progressStatus)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(JIKAStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("peer.connection.progress")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .phoneCard()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PhoneDisconnectButton(title: model.phase == .connected ? "connection.disconnect" : "connection.close") {
                show(nil)
                Task { await disconnect(); dismiss() }
            }
            .accessibilityIdentifier("peer.disconnect")
        }
        .navigationTitle(model.phase == .connected ? "" : displayName)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: presentedTool) { selected in
            switch selected {
            case .terminal:
                TerminalPage(model: model, display: model.terminalDisplay, peerName: displayName,
                             onReturn: { show(nil) })
            case .screen:
                RegisteredPeerScreenContent(model: model)
            }
        }
        .onChange(of: model.phase) { _, phase in
            if phase != .connected { tool = nil }
        }
        .onChange(of: model.remoteTerminalAllowed) { _, allowed in
            if !allowed && tool == .terminal {
                if model.phase == .connected && model.terminalChannelReady { displayedTerminalConnection = nil }
                tool = nil
            }
        }
        .onChange(of: model.authorizedTerminalReturn) { _, permission in
            if let permission, tool != .screen, model.phase == .connected,
               permission.mayReturn(to: displayedTerminalConnection), TerminalLaunchButton.open(model) {
                show(.terminal)
            }
        }
        .onChange(of: model.remoteScreenAvailable) { _, available in
            if !available && tool == .screen {
                if model.phase == .connected { displayedScreenConnection = nil }
                tool = nil
            }
        }
        .onChange(of: model.authorizedScreenReturn) { _, permission in
            if let permission, tool != .terminal, model.remoteScreenAvailable,
               permission.mayReturn(to: displayedScreenConnection) {
                show(.screen)
            }
        }
    }
}

@MainActor
private struct PhoneSettings: View {
    @ObservedObject var connections: OutgoingConnections
    @AppStorage(DeviceDisplayName.preferenceKey) private var savedName = ""

    var body: some View {
        let setup = connections.setup
        return Form {
            Section(DeviceConnectionDiagram.localDeviceLabel) {
                NavigationLink {
                    DeviceNameSettings()
                } label: {
                    LabeledContent("device.display.name") { Text(verbatim: DeviceDisplayName.normalized(savedName) ?? DeviceDisplayName.systemName) }
                }
                .accessibilityIdentifier("phone.settings.editName")
            }
            .listRowBackground(JIKAStyle.surface)
            Section("appearance.title") {
                JIKAAppearancePicker()
            }
            .listRowBackground(JIKAStyle.surface)
            ScreenQualitySettings()
                .listRowBackground(JIKAStyle.surface)
            RegisteredConnectionSettings(model: setup)
                .listRowBackground(JIKAStyle.surface)
            CloudDeviceDirectorySettings(model: setup)
                .listRowBackground(JIKAStyle.surface)
            if !setup.registeredPeerFingerprints.isEmpty {
                Section("pairing.devices.title") {
                    ForEach(setup.registeredPeerFingerprints, id: \.self) { fingerprint in
                        let name = connections.targets.first { $0.id == fingerprint }?.name
                            ?? setup.rememberedDisplayName(for: fingerprint) ?? L("pairing.device.title")
                        NavigationLink {
                            PhoneRegisteredDeviceSettings(connections: connections, name: name, fingerprint: fingerprint)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: name).font(.body.weight(.semibold))
                                Text(verbatim: groupedFingerprint(fingerprint))
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundStyle(JIKAStyle.muted)
                            }
                        }
                    }
                }
                .listRowBackground(JIKAStyle.surface)
            }
            CloudSharingSection(model: setup)
                .disabled(setup.identityError != nil || setup.personalPairing != nil || setup.personalDiscoveryBusy)
                .listRowBackground(JIKAStyle.surface)
            PairingResetSection(connections: connections)
                .listRowBackground(JIKAStyle.surface)
            Section {
                NavigationLink {
                    DebugLogView()
                } label: {
                    Label("debug.log.title", systemImage: "list.bullet.rectangle")
                }
                .accessibilityIdentifier("phone.settings.debugLog")
            }
            .listRowBackground(JIKAStyle.surface)
        }
        .phoneGroupedSurface()
        .textCase(nil)
        .navigationTitle("settings.title")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct PhoneRegisteredDeviceSettings: View {
    @ObservedObject var connections: OutgoingConnections
    let name: String
    let fingerprint: String
    @State private var removing = false
    @Environment(\.dismiss) private var dismiss

    private var linkActive: Bool {
        guard let model = connections.link(for: fingerprint)?.model else { return false }
        return model.cloudBusy || (model.phase != .idle && model.phase != .ended)
    }

    var body: some View {
        Form {
            Section("pairing.key.fingerprint") {
                Text(verbatim: groupedFingerprint(fingerprint))
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
            .listRowBackground(JIKAStyle.surface)
            Section {
                Button("pairing.unpair", role: .destructive) { removing = true }
                    .disabled(linkActive)
            } footer: {
                if linkActive { Text("pairing.unpair.disconnect.first") }
            }
            .listRowBackground(JIKAStyle.surface)
        }
        .phoneGroupedSurface()
        .navigationTitle(name)
        .confirmationDialog("pairing.unpair.device.prompt", isPresented: $removing, titleVisibility: .visible) {
            Button("pairing.unpair", role: .destructive) {
                guard !linkActive, connections.setup.selectRegisteredPeer(fingerprint) else { return }
                connections.setup.forgetPeer()
                dismiss()
            }
        }
    }
}

private struct DeviceNameSettings: View {
    @AppStorage(DeviceDisplayName.preferenceKey) private var savedName = ""
    @State private var draft = ""
    @FocusState private var isEditing: Bool

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                TextField("device.display.name", text: $draft, prompt: Text(verbatim: DeviceDisplayName.systemName))
                    .autocorrectionDisabled()
                    .focused($isEditing)
                    .submitLabel(.done)
                    .onSubmit(save)
                    .accessibilityLabel("device.display.name.local")
                    .accessibilityIdentifier("phone.settings.deviceName")
            } footer: {
                Text(.deviceDisplayNameHint(DeviceDisplayName.systemName))
            }
            .listRowBackground(JIKAStyle.surface)
        }
        .phoneGroupedSurface()
        .navigationTitle("device.display.name")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("action.save", action: save)
                    .disabled((DeviceDisplayName.normalized(draft) ?? "") == savedName)
                    .accessibilityIdentifier("phone.settings.saveDeviceName")
            }
        }
        .onChange(of: savedName, initial: true) { _, name in draft = name }
    }

    private func save() {
        DeviceDisplayName.save(draft)
        draft = DeviceDisplayName.customName(in: .standard) ?? ""
        isEditing = false
        dismiss()
    }
}
