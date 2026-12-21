import SwiftUI

@MainActor
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var connections: OutgoingConnections
    let lifecycle: PhoneConnectionLifecycle
    @ObservedObject var appLock: PhoneAppLock
    @StateObject private var guests = OutgoingGuests()
    @StateObject private var presenter = PhonePeerPresenter()
    @State private var path: [Destination] = []
    @State private var alertNavigationID: UUID?
    @State private var requestedAlert: APNSGateway.TerminalAlert?
    // nil while a previous presentation is closing. UIKit can finish an
    // unanimated dismissal within a single SwiftUI update, so a Boolean
    // can change twice without triggering onChange. Each completion needs
    // a distinct value to recheck the latest tap, scene and lock.
    @State private var alertPresentationReady: UUID? = UUID()
    @State private var invalidAlert = false

    private enum Destination: Hashable {
        case settings
        case peer(String, PhonePeerTool?, previousConnection: Date? = nil)
        case terminalAlert(String, UUID)
        case guest(UUID, PhonePeerTool?)

        var registeredPeer: String? {
            if case .peer(let id, _, _) = self { return id }
            if case .terminalAlert(let id, _) = self { return id }
            return nil
        }
    }

    private var navigation: some View {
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
                    case .terminalAlert(let id, let event):
                        if let link = connections.link(for: id) {
                            PhonePeerDetail(link: link, connections: connections, initialTool: nil,
                                            previousConnection: nil, alert: alert(for: event),
                                            openSettings: { path.append(.settings) })
                        } else {
                            ContentUnavailableView("terminal.alerts.unavailable", systemImage: "bell.slash")
                        }
                    case .guest(let id, let tool):
                        if let guest = guests.sessions.first(where: { $0.id == id }) {
                            PhoneGuestPeerDetail(session: guest, initialTool: tool, openSettings: { path.append(.settings) })
                        } else {
                            ContentUnavailableView("transport.connection.ended.status", systemImage: "network.slash")
                        }
                    case .peer(let id, let tool, let previousConnection):
                        if let link = connections.link(for: id) {
                            PhonePeerDetail(link: link, connections: connections, initialTool: tool,
                                            previousConnection: previousConnection,
                                            openSettings: { path.append(.settings) })
                        } else {
                            ContentUnavailableView("transport.connection.ended.status", systemImage: "network.slash")
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        ZStack {
            if appLock.isLocked {
                JIKAStyle.canvas.ignoresSafeArea()
            } else {
                navigation.id(alertNavigationID)
            }
        }
        .environmentObject(appLock)
        .environmentObject(presenter)
        .tint(JIKAStyle.accentText)
        .background { PhoneAppLockOverlay(appLock: appLock) }
        .background(alignment: .bottomTrailing) {
            // Live transports outlast the navigation stack, including while the app is locked.
            ZStack {
                TransportView(transport: connections.setup.transport)
                ForEach(connections.links) { link in
                    TransportView(transport: link.model.transport)
                        .id(ObjectIdentifier(link.model.transport))
                }
                ForEach(guests.sessions) { session in
                    TransportView(transport: session.model.transport)
                }
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .background { PresentationWindowReader(presenter: presenter).frame(width: 0, height: 0) }
        .onReceive(NotificationCenter.default.publisher(for: PeerPresentationRequest.received)) { notice in
            guard let request = notice.object as? PeerPresentationRequest, !request.claimed,
                  scenePhase == .active, !appLock.isShielded,
                  connections.links.contains(where: { $0.model === request.model }) else { return }
            presenter.present(request)
        }
        .onChange(of: appLock.isShielded || scenePhase == .background) { _, shielded in
            if shielded { presenter.dismiss() }
        }
        .onAppear {
            lifecycle.appLock = appLock
            lifecycle.observeGuests(guests)
        }
        .onReceive(connections.terminalAlertTaps) { _ in
            followPendingAlert()
        }
        .onChange(of: alertPresentationReady) { _, ready in
            if ready != nil { followPendingAlert() }
        }
        .alert("terminal.alerts.unavailable", isPresented: $invalidAlert) {
            Button("OK", role: .cancel) {}
        }
        .onChange(of: appLock.isLocked, initial: true) { _, locked in
            if locked {
                path.removeAll()
                requestedAlert = nil
                connections.forgetVisibleTool()
            }
        }
        .onChange(of: path) { previous, current in
            if let request = requestedAlert, !current.contains(.terminalAlert(request.sender, request.id)) {
                requestedAlert = nil
            }
            // Settings opened from a connected Mac sit above it: the Mac's page has not been left.
            if let id = previous.last?.registeredPeer, !current.contains(where: { $0.registeredPeer == id }) {
                connections.forgetVisibleTool(for: id)
            }
        }
        .onChange(of: scenePhase == .active && !appLock.isShielded, initial: true) { _, accessible in
            if accessible {
                GuestDiagnostics.record("viewer.app.active")
                connections.setup.reloadIdentityIfUnavailable()
                lifecycle.becameActive()
                connections.setup.startPersonalDiscovery(deviceName: DeviceDisplayName.current)
                if connections.pendingAlertTap != nil {
                    followPendingAlert()
                } else if !appLock.isEnabled, path.isEmpty, let target = connections.restoreVisibleTool() {
                    path.append(.peer(target.fingerprint, target.tool, previousConnection: target.source))
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background {
                GuestDiagnostics.record("viewer.app.background")
                connections.setup.stopPersonalDiscovery()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: DeviceDisplayName.didChange)) { _ in
            if scenePhase == .active && !appLock.isShielded {
                connections.setup.startPersonalDiscovery(deviceName: DeviceDisplayName.current)
            }
        }
    }

    // A dismissed cover may cause SwiftUI to rebuild its underlying detail.
    // Consume the requested tab once in the root, and never replay a previous
    // notification when a different alert replaces this navigation stack.
    private func alert(for event: UUID) -> Binding<APNSGateway.TerminalAlert?> {
        Binding(get: { scenePhase == .active && !appLock.isShielded && requestedAlert?.id == event ? requestedAlert : nil },
                set: { if $0 == nil, requestedAlert?.id == event { requestedAlert = nil } })
    }

    private func followPendingAlert() {
        guard let tap = connections.pendingAlertTap, scenePhase == .active, !appLock.isShielded,
              alertPresentationReady != nil else { return }
        lifecycle.becameActive()
        if presenter.owningWindow?.rootViewController?.presentedViewController != nil,
           let notice = connections.setup.verifiedTerminalAlert(signal: tap.signal, kind: tap.kind) {
            if let tab = notice.tab, let link = connections.link(for: notice.sender),
               presenter.handleTerminalAlert(tab, in: link.model) {
                connections.pendingAlertTap = nil
                if link.model.selectedRemoteTerminalTabID == tab {
                    link.model.terminalAlertMessage = notice.message == nil ? nil : notice
                }
                connections.rememberVisibleTool(.terminal, for: notice.sender)
            } else {
                // UIKit cannot present our new terminal until the previous
                // tool has finished dismissing. Recheck the lock on return.
                alertPresentationReady = nil
                presenter.dismissForTerminalAlert(keeping: connections.link(for: notice.sender)?.model) {
                    alertPresentationReady = UUID()
                }
            }
            return
        }
        connections.pendingAlertTap = nil
        guard let notice = connections.followTerminalAlert(tap) else {
            invalidAlert = true
            return
        }
        presenter.dismiss()
        // Rebuild the presentation stack even if a different tool covers this
        // same Mac. Keep the transports and the app lock outside that stack.
        alertNavigationID = notice.id
        requestedAlert = notice
        path = [.terminalAlert(notice.sender, notice.id)]
    }
}

@MainActor
private struct PhonePeerDetail: View {
    let link: OutgoingConnections.Link
    @ObservedObject var connections: OutgoingConnections
    @ObservedObject var model: SessionModel
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var tool: PhonePeerTool?
    @State private var displayedTerminalConnection: Date?
    @State private var displayedScreenConnection: Date?
    @Binding private var terminalAlert: APNSGateway.TerminalAlert?
    @State private var alertIssue: String?
    private var startingLocalRoute: LocalDirectRoute? { connections.startingLocalRoute(link.id) }

    init(link: OutgoingConnections.Link, connections: OutgoingConnections, initialTool: PhonePeerTool?, previousConnection: Date?,
         alert: Binding<APNSGateway.TerminalAlert?> = .constant(nil),
         openSettings: @escaping () -> Void) {
        self.link = link
        self.connections = connections
        self.model = link.model
        self.openSettings = openSettings
        _terminalAlert = alert
        // A cold launch shows connection progress until the new Mac session grants the requested tool.
        _tool = State(initialValue: previousConnection == nil ? initialTool : nil)
        let source = previousConnection ?? link.model.connectedAt
        _displayedTerminalConnection = State(initialValue: initialTool == .terminal ? source : nil)
        _displayedScreenConnection = State(initialValue: initialTool == .screen ? source : nil)
    }

    private var displayName: String { link.name }

    private var waitingToReconnect: Bool {
        connections.retryingVisibleToolFor == link.id &&
            (model.phase == .idle || model.connectionRejectionReason == .alreadyConnected ||
             (model.phase == .ended && model.transport.connectionWasInterrupted))
    }

    private var progressStatus: String {
        if model.usesLocalSignaling || model.usesServerSignaling { return model.statusText }
        return (model.usesPushSignaling ? model.pushStatus : model.cloudStatus) ?? model.statusText
    }

    private var displayedProgress: ConnectionProgress? {
        if let progress = model.connectionProgress { return progress }
        guard let startingLocalRoute, model.phase == .idle else { return nil }
        return ConnectionProgress(method: .local(startingLocalRoute), usesSTUN: false, stage: .discovering)
    }

    private func show(_ next: PhonePeerTool?) {
        terminalAlert = nil
        displayedTerminalConnection = next == .terminal ? model.connectedAt : nil
        displayedScreenConnection = next == .screen ? model.connectedAt : nil
        tool = next
        if let next { connections.rememberVisibleTool(next, for: link.id) }
        else { connections.forgetVisibleTool(for: link.id) }
    }

    private func consumeNotification(_ id: UUID, _ permitted: Bool) -> Bool {
        guard let notice = terminalAlert, id == notice.id else { return false }
        terminalAlert = nil
        guard permitted, link.id == notice.sender, connections.setup.hasCurrentSubscription(for: notice),
              connections.link(for: link.id)?.model === model else {
            alertIssue = L("terminal.alerts.unavailable")
            return false
        }
        return true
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
                                 showScreen: { show(.screen) }, notification: terminalAlert,
                                 consumeNotification: consumeNotification)
                if model.supportsTerminalAlerts {
                    TerminalAlertToggle(model: model)
                        .padding(16)
                        .phoneCard()
                }
                if let alertIssue {
                    Label(alertIssue, systemImage: "bell.slash")
                        .font(.callout)
                        .accessibilityIdentifier("terminal.alerts.issue")
                }
                ConnectionStatusSections(model: model, peerName: displayName, isVisible: tool == nil)
            } else if let error = model.error, !waitingToReconnect {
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
                        Button("action.try.again") { connections.connect(to: link.id) }.buttonStyle(JIKAPrimaryButtonStyle())
                    }
                    if model.connectionRejectionReason == nil {
                        NATDiagnosticButton()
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
                    if waitingToReconnect || startingLocalRoute != nil || (model.phase != .ended && model.phase != .idle) { ProgressView() }
                    Text(waitingToReconnect ? L("connection.restoring") : progressStatus)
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
                Task { await connections.disconnect(link.id); dismiss() }
            }
            .accessibilityIdentifier("peer.disconnect")
        }
        .navigationTitle(model.phase == .connected ? "" : displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.phase == .connected {
                ToolbarItem(placement: .topBarTrailing) {
                    PhoneDeviceDetailsLink(connections: connections, name: displayName, fingerprint: link.id)
                }
            }
        }
        .phoneSettingsToolbarButton(id: "peer.settings", action: openSettings)
        .onChange(of: terminalAlert?.tab.map { model.alertTabState($0) }, initial: true) { _, state in
            guard let notice = terminalAlert, let tab = notice.tab, let state else { return }
            switch state {
            case .connecting, .waitingForPermission: break
            case .needsCatalog: model.requestAlertTabs()
            case .ready:
                if model.openAlertTab(tab) {
                    model.terminalAlertMessage = notice.message == nil ? nil : notice
                    show(.terminal)
                }
            case .missing, .denied:
                terminalAlert = nil
                alertIssue = L(state == .missing ? "terminal.alerts.closed" : "terminal.alerts.unavailable")
            }
        }
        .task(id: model.phase == .connected ? terminalAlert?.id : nil) {
            guard let pending = terminalAlert, model.phase == .connected else { return }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            if terminalAlert?.id == pending.id {
                terminalAlert = nil
                alertIssue = L(pending.action == nil ? "terminal.remote.tab.list.failed" : "terminal.alerts.unavailable")
            }
        }
        .fullScreenCover(item: presentedTool) { selected in
            switch selected {
            case .terminal:
                PhoneRegisteredTerminal(model: model, browser: model.browser, peerName: displayName,
                                        onReturn: { show(nil) })
            case .screen:
                RegisteredPeerScreenContent(model: model, onReturn: { show(nil) })
            }
        }
        .onChange(of: model.selectedRemoteTerminalTabID, initial: true) { _, _ in
            if let tool { connections.rememberVisibleTool(tool, for: link.id) }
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
        .onChange(of: model.authorizedTerminalReturn, initial: true) { _, permission in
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
        .onChange(of: model.authorizedScreenReturn, initial: true) { _, permission in
            if let permission, tool != .terminal, model.remoteScreenAvailable,
               permission.mayReturn(to: displayedScreenConnection) {
                show(.screen)
            }
        }
    }
}

@MainActor
struct PhoneRegisteredTerminal: View {
    private struct BrowserLink: Identifiable {
        let url: URL
        var id: URL { url }
    }

    let model: SessionModel
    @ObservedObject var browser: BrowserTunnelSession
    let peerName: String
    let onReturn: () -> Void
    @EnvironmentObject private var presenter: PhonePeerPresenter
    @State private var link: BrowserLink?

    var body: some View {
        TerminalPage(model: model, peerName: peerName,
                     onReturn: onReturn, onOpenURL: linkHandler,
                     presentation: presenter.terminalRequest.flatMap { $0.model === model ? $0 : nil },
                     closePresentation: presenter.closeTerminalRequest)
            .id(presenter.terminalNavigationID)
            .background { PresentationWindowReader(presenter: presenter, terminal: model).frame(width: 0, height: 0) }
            .onDisappear {
                if let request = presenter.terminalRequest, request.model === model {
                    presenter.closeTerminalRequest(request)
                }
            }
            .fullScreenCover(item: $link) { destination in
                RemoteBrowserView(session: browser, initialURL: destination.url, onBack: { link = nil })
            }
            .onChange(of: browser.allowed) { _, allowed in
                if !allowed { link = nil }
            }
    }

    private var linkHandler: ((URL) -> Void)? {
        guard browser.allowed else { return nil }
        return { url in
            guard link == nil, browser.allowed, model.phase == .connected else { return }
            link = BrowserLink(url: url)
        }
    }
}

@MainActor
struct PhoneSettings: View {
    @ObservedObject var connections: OutgoingConnections
    @AppStorage(DeviceDisplayName.preferenceKey) private var savedName = ""

    var body: some View {
        settingsForm("settings.title") {
            Section {
                NavigationLink { connectionSettings } label: {
                    Label("connection.list.title", systemImage: "network")
                }
                NavigationLink {
                    settingsForm("screen.sharing.title") {
                        ScreenQualitySettings().listRowBackground(JIKAStyle.surface)
                    }
                } label: {
                    Label("screen.sharing.title", systemImage: "display")
                }
                NavigationLink { generalSettings } label: {
                    Label("settings.general", systemImage: "gearshape")
                }
                NavigationLink { KeyboardLayoutLibraryView() } label: {
                    Label("keyboard.library.title", systemImage: "keyboard")
                }
                .accessibilityIdentifier("phone.settings.keyboard.layouts")
            }
            .listRowBackground(JIKAStyle.surface)
            PhoneAboutSettings()
                .listRowBackground(JIKAStyle.surface)
        }
    }

    private var generalSettings: some View {
        settingsForm("settings.general") {
            Section("appearance.app.title") {
                JIKAAppearancePicker()
            }
            .listRowBackground(JIKAStyle.surface)
            PhoneAppLockSettings()
                .listRowBackground(JIKAStyle.surface)
            PasteHistorySettingsSection()
        }
    }

    // Internal so the hosted test can render this page without navigating to it.
    var connectionSettings: some View {
        let setup = connections.setup
        return settingsForm("connection.list.title") {
            Section(DeviceConnectionDiagram.localDeviceLabel) {
                NavigationLink {
                    DeviceNameSettings()
                } label: {
                    LabeledContent("device.display.name") { Text(verbatim: DeviceDisplayName.normalized(savedName) ?? DeviceDisplayName.systemName) }
                }
                .accessibilityIdentifier("phone.settings.editName")
                OwnFingerprintRow(model: setup)
            }
            .listRowBackground(JIKAStyle.surface)
            ConnectionRouteSettings(model: setup)
                .listRowBackground(JIKAStyle.surface)
            CloudDeviceDirectorySettings(model: setup)
                .listRowBackground(JIKAStyle.surface)
            if !setup.registeredPeerFingerprints.isEmpty {
                Section("pairing.paired") {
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
            PairingResetSection(connections: connections)
                .listRowBackground(JIKAStyle.surface)
        }
    }

    private func settingsForm<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        Form(content: content)
            .phoneGroupedSurface()
            .textCase(nil)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct PhoneAppLockSettings: View {
    @EnvironmentObject private var appLock: PhoneAppLock

    var body: some View {
        Section {
            Toggle("app.lock.settings.toggle", isOn: Binding(get: { appLock.isEnabled }, set: { appLock.setEnabled($0) }))
                .disabled(appLock.isAuthenticating)
                .accessibilityIdentifier("phone.settings.appLock")
            if appLock.isEnabled {
                Picker("app.lock.delay", selection: $appLock.reauthenticationMinutes) {
                    Text("app.lock.delay.immediately").tag(0)
                    ForEach(1...30, id: \.self) { minutes in
                        Text(.appLockDelayMinutes(minutes)).tag(minutes)
                    }
                }
                .pickerStyle(.navigationLink)
                .accessibilityIdentifier("phone.settings.appLockDelay")
            }
        } header: {
            Text("app.lock.settings.title")
        } footer: {
            if let error = appLock.errorMessage {
                Text(verbatim: error).foregroundStyle(.red)
            } else if appLock.isEnabled {
                Text("app.lock.delay.hint")
            } else {
                Text("app.lock.settings.hint")
            }
        }
    }
}

@MainActor
struct PhoneRegisteredDeviceSettings: View {
    @ObservedObject var connections: OutgoingConnections
    let name: String
    let fingerprint: String
    @State private var removing = false
    @State private var removalError: String?
    @Environment(\.dismiss) private var dismiss

    private var linkActive: Bool {
        if connections.isStartingConnection(to: fingerprint) { return true }
        guard let model = connections.link(for: fingerprint)?.model else { return false }
        return model.cloudBusy || (model.phase != .idle && model.phase != .ended)
    }

    var body: some View {
        Form {
            PeerConnectionRoutes(connections: connections, fingerprint: fingerprint)
            if let registration = connections.setup.mcpRegistration(for: fingerprint) {
                Section {
                    PeerPresentationPreferences(registration: registration, defaults: connections.setup.cloudPreferences)
                } header: {
                    Text("mcp.viewer.mac.requests")
                } footer: {
                    Text("mcp.viewer.open.hint")
                }
                .listRowBackground(JIKAStyle.surface)
            }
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
                if let removalError { Text(verbatim: removalError).foregroundStyle(.red) }
            }
            .listRowBackground(JIKAStyle.surface)
        }
        .phoneGroupedSurface()
        .textCase(nil)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("pairing.unpair.device.prompt", isPresented: $removing, titleVisibility: .visible) {
            Button("pairing.unpair", role: .destructive) {
                guard !linkActive else { return }
                guard connections.setup.selectRegisteredPeer(fingerprint), connections.setup.forgetPeer() else {
                    removalError = connections.setup.error
                    return
                }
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
