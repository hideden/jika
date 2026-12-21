import Combine
import SwiftUI

@MainActor
struct PhoneExchangeContent<Content: View>: View {
    let connections: OutgoingConnections
    @ObservedObject var guests: OutgoingGuests
    @ViewBuilder let content: (@escaping (GuestExchangeMethod) -> Void, @escaping (KeyRegistrationMethod) -> Void) -> Content
    @State private var presentation: PhoneExchangeRequest?
    @AppStorage(ConnectionRoute.guest.preferenceKey) private var guestEnabled = true

    var body: some View {
        content(openGuest) { method in
            guard presentation == nil, connections.setup.canUseRegistrationInvite else { return }
            presentation = PhoneExchangeRequest(destination: .registration(method))
        }
            .sheet(item: $presentation, onDismiss: guests.releaseUnused) { request in
                exchange(request) { presentation = nil }
            }
            .onChange(of: presentation?.isRegistration == true) { wasRegistering, isRegistering in
                if wasRegistering && !isRegistering { connections.setup.cancelKeyRegistration() }
            }
            .onChange(of: guestEnabled) { _, enabled in
                if !enabled, presentation?.isRegistration == false { presentation = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: .connectionRoutesChanged, object: connections.setup.cloudPreferences)) { _ in
                if !connections.setup.isConnectionRouteEnabled(.apns),
                   !connections.setup.isConnectionRouteEnabled(.signaling), presentation?.isRegistration == true {
                    presentation = nil
                }
            }
    }

    @ViewBuilder
    private func exchange(_ request: PhoneExchangeRequest, close: @escaping () -> Void) -> some View {
        switch request.destination {
        case .registration(let method):
            PhonePushRegistration(model: connections.setup, initialMethod: method)
        case .exchange(let session):
            PhoneGuestSheet(session: session, connections: connections, guests: guests, close: close)
        case .configurationError(let message):
            PhoneGuestConfigurationError(message: message)
        }
    }

    private func openGuest(_ method: GuestExchangeMethod) {
        guard presentation == nil, method.isEnabled(in: connections.setup.cloudPreferences) else { return }
        let destination: PhoneExchangeRequest.Destination
        do {
            let session = try guests.open(method, stunURL: connections.setup.configuredSTUN)
            destination = .exchange(session)
        } catch {
            destination = .configurationError(error.localizedDescription)
        }
        presentation = PhoneExchangeRequest(destination: destination)
    }

}

private struct PhoneExchangeRequest: Identifiable {
    enum Destination {
        case registration(KeyRegistrationMethod)
        case exchange(OutgoingGuest)
        case configurationError(String)
    }

    let id = UUID()
    let destination: Destination
    var isRegistration: Bool {
        if case .registration = destination { return true }
        return false
    }
}

private struct PhoneGuestSheet: View {
    @State var session: OutgoingGuest
    let connections: OutgoingConnections
    let guests: OutgoingGuests
    let close: () -> Void
    @State private var failure: String?

    var body: some View {
        Group {
            switch session.method {
            case .qr, .code:
                GuestConnectionView(hosting: false, stunURL: session.stunURL, method: session.method,
                                    retainedModel: session.model)
            case .manual:
                PhoneManualGuestExchange(model: session.model, stunURL: session.stunURL)
            }
        }
        .id(session.id)
        .environment(\.phoneGuestMethod, Binding(get: { session.method }, set: { method in
            guard method != session.method else { return }
            do {
                session = try guests.open(method, stunURL: connections.setup.configuredSTUN)
            } catch { failure = error.localizedDescription }
        }))
        .onReceive(session.model.$phase.removeDuplicates()) { phase in
            if phase == .connected || (phase == .ended && !session.method.isEnabled(in: connections.setup.cloudPreferences)) { close() }
        }
        .alert("guest.connection.start.failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("action.close", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }
}

@MainActor
struct PhoneGuestConnectionMethods: View {
    let methods: [GuestExchangeMethod]
    let guests: [OutgoingGuest]
    let open: (GuestExchangeMethod) -> Void
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(spacing: 0) {
                ForEach(methods, id: \.self) { method in
                    if method != methods.first { Divider().padding(.leading, 56) }
                    methodRow(method)
                }
            }
            .padding(.top, 8)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("guest.connect.action")
                        .font(.callout.weight(.semibold))
                    Text("guest.connect.summary")
                        .font(.footnote)
                        .foregroundStyle(JIKAStyle.muted)
                }
            } icon: {
                Image(systemName: "person")
                    .font(.callout.weight(.semibold))
            }
            .foregroundStyle(JIKAStyle.ink)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 14)
    }

    private func methodRow(_ method: GuestExchangeMethod) -> some View {
        let pending = guests.first { $0.method == method && $0.phase != .ended && $0.phase != .connected }
        let title = switch method {
        case .qr: L("qr.code.title")
        case .code: L("invitation.code.enter")
        case .manual: L("exchange.manual.issue")
        }
        return Button { open(method) } label: {
            HStack(spacing: 12) {
                ConnectionGlyph(systemName: method.symbol, tint: JIKAStyle.accentText, size: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: pending == nil ? title : method.continueTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(JIKAStyle.ink)
                    if let deadline = pending?.deadline {
                        GuestExchangeCountdown(deadline: deadline, accessibilityName: "guest.connection.time.remaining",
                                               identifier: method.remainingID)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(JIKAStyle.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(method.buttonID)
    }
}

@MainActor
struct PhoneGuestPeerDetail: View {
    let session: OutgoingGuest
    @State private var displayName: String
    @Environment(\.dismiss) private var dismiss
    @State private var tool: PhonePeerTool?
    @State private var screenAvailable = false
    private let openSettings: (() -> Void)?

    init(session: OutgoingGuest, initialTool: PhonePeerTool? = nil, openSettings: (() -> Void)? = nil) {
        self.session = session
        self.openSettings = openSettings
        _displayName = State(initialValue: session.name)
        _screenAvailable = State(initialValue: session.model.remoteScreenAvailable)
        _tool = State(initialValue: initialTool)
    }

    var body: some View {
        PhonePeerOverview {
            PhoneConnectedHeader(name: displayName, transport: session.model.transport)
            if let terminal = session.model.terminalSession {
                PhonePeerActions(model: terminal, files: terminal.files, browser: terminal.browser, screenThumbnail: session.model.screenThumbnail,
                                 screenAvailable: screenAvailable, screenID: "guest.screen.open",
                                 canControlScreen: session.model.canSendRemoteControl,
                                 showTerminal: { tool = .terminal }, showScreen: { tool = .screen })
            }
            ConnectionStatusSections(guest: session.model, peerName: displayName, isVisible: tool == nil)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PhoneDisconnectButton(title: "connection.disconnect", action: session.model.stop)
                .accessibilityIdentifier("guest.disconnect")
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .phoneSettingsToolbarButton(id: "guest.settings", action: openSettings)
        .fullScreenCover(item: $tool) { selected in
            switch selected {
            case .screen:
                ScreenStreamPage(screen: session.model)
            case .terminal:
                if let terminal = session.model.terminalSession {
                    TerminalPage(model: terminal, peerName: displayName)
                        .onReceive(terminal.$remoteTerminalAllowed.removeDuplicates()) { allowed in
                            if !allowed { tool = nil }
                        }
                }
            }
        }
        .onReceive(session.model.$remoteScreenAvailable.removeDuplicates()) { available in
            screenAvailable = available
            if !available && tool == .screen { tool = nil }
        }
        .onReceive(session.model.$peerDisplayName.compactMap { $0 }.removeDuplicates()) { displayName = $0 }
        .onReceive(session.model.$phase.removeDuplicates()) { phase in
            if phase != .connected {
                tool = nil
                dismiss()
            }
        }
    }
}

@MainActor
struct PhonePeerActions: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var files: FileTransferSession
    @ObservedObject var browser: BrowserTunnelSession
    @State private var showingBrowser = false
    @State private var showingFiles = false
    @ObservedObject var screenThumbnail: ScreenThumbnailStore
    let screenAvailable: Bool
    let screenID: String
    let canControlScreen: Bool
    let showTerminal: () -> Void
    let showScreen: () -> Void
    var notification: APNSGateway.TerminalAlert? = nil
    var consumeNotification: ((UUID, Bool) -> Bool)? = nil
    @ScaledMetric(relativeTo: .body) private var toolWidth: CGFloat = 142

    // Each service advertises its grant independently after authentication.
    // Wait for that specific tile, not for terminal access or a tab catalog.
    private var readyNotification: APNSGateway.TerminalAlert? {
        guard let notification, let action = notification.action, !model.isGuestTerminal,
              model.phase == .connected, model.isConnectingToPeer, model.supportsTerminalAlerts,
              model.peerPublicKeys?.fingerprint == notification.sender else { return nil }
        switch action {
        case .home: return notification
        case .screen: return screenAvailable ? notification : nil
        case .files: return files.access == .off ? nil : notification
        case .browser: return browser.allowed ? notification : nil
        }
    }

    var body: some View {
        tiles.onChange(of: readyNotification, initial: true) { _, notice in
            guard let notice, let action = notice.action, let consumeNotification else { return }
            switch action {
            case .home: _ = consumeNotification(notice.id, true)
            case .screen:
                if consumeNotification(notice.id, model.remoteScreenAvailable) { showScreen() }
            case .files:
                if consumeNotification(notice.id, files.access != .off) { showingFiles = true }
            case .browser(let address):
                let request = PeerPresentationRequest(id: notice.id, content: .browser(address), model: model,
                                                      reportsResult: false)
                if consumeNotification(notice.id, request.current) {
                    NotificationCenter.default.post(name: PeerPresentationRequest.received, object: request)
                }
            }
        }
    }

    @ViewBuilder private var tiles: some View {
        let toolCount = [model.remoteTerminalAllowed, screenAvailable, files.access != .off, browser.allowed].filter { $0 }.count
        if toolCount > 0 {
            let columns: [GridItem] = toolCount > 1
                ? [GridItem(.adaptive(minimum: toolWidth), spacing: 12)] : [GridItem(.flexible())]
            LazyVGrid(columns: columns, spacing: 12) {
                if model.remoteTerminalAllowed {
                    TerminalLaunchButton(model: model, showTerminal: showTerminal)
                        .labelStyle(PhoneToolTileStyle(tool: .terminal, tabs: model.remoteTerminalTabs,
                                                     allowsInput: model.remoteTerminalInputAllowed))
                }
                if screenAvailable {
                    Button("screen.sharing.open", systemImage: "display") {
                        GuestDiagnostics.record("viewer.screen.tapped")
                        showScreen()
                    }
                    .labelStyle(PhoneToolTileStyle(tool: .screen, preview: screenThumbnail.snapshot,
                                                  allowsInput: canControlScreen))
                    .accessibilityIdentifier(screenID)
                }
                if files.access != .off {
                    Button("files.transfer.title", systemImage: "folder") { showingFiles = true }
                        .labelStyle(PhoneToolTileStyle(tool: .files, allowsInput: files.access == .readWrite))
                        .accessibilityLabel("files.transfer.title")
                        .accessibilityValue(Text(verbatim: PhoneToolKind.files.accessCaption(allowsInput: files.access == .readWrite)))
                        .accessibilityIdentifier("peer.files.open")
                }
                if browser.allowed {
                    Button("browser.title", systemImage: "globe") { showingBrowser = true }
                        .labelStyle(PhoneToolTileStyle(tool: .browser, allowsInput: true))
                        .accessibilityIdentifier("peer.browser.open")
                }
            }
            .buttonStyle(.plain)
            .fullScreenCover(isPresented: $showingFiles) { RemoteFileBrowser(model: model) }
            .fullScreenCover(isPresented: $showingBrowser) {
                RemoteBrowserView(session: browser)
            }
        } else {
            PhonePendingPermissions(guest: model.isGuestTerminal)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("peer.actions.waiting")
        }
    }
}

/// What a Mac can allow, in the order the tiles appear.
enum PhoneToolKind: CaseIterable {
    case terminal, screen, files, browser

    var title: String {
        switch self {
        case .terminal: L("terminal.title")
        case .screen: L("screen.sharing.title")
        case .files: L("files.transfer.title")
        case .browser: L("browser.title")
        }
    }

    var symbol: String {
        switch self {
        case .terminal: "terminal"
        case .screen: "display"
        case .files: "folder"
        case .browser: "globe"
        }
    }

    /// The granted level, in the words the Mac's permission list uses.
    func accessCaption(allowsInput: Bool) -> String {
        switch self {
        case .terminal, .screen: allowsInput ? L("peer.tool.access.control") : L("peer.tool.access.view.only")
        case .files: allowsInput ? L("files.permission.read.write") : L("files.permission.read.only")
        case .browser: L("browser.via.connected.mac")
        }
    }
}

// A new registration starts with everything off, so this is the first thing a new user sees after connecting.
private struct PhonePendingPermissions: View {
    let guest: Bool
    @ScaledMetric(relativeTo: .body) private var tileWidth: CGFloat = 132

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("peer.permissions.pending.title")
                    .font(.headline)
                    .foregroundStyle(JIKAStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: guest ? L("peer.permissions.pending.guest")
                    : L(.peerPermissionsPendingHint(DeviceConnectionDiagram.localDeviceModel)))
                    .font(.subheadline)
                    .foregroundStyle(JIKAStyle.muted)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 10, alignment: .top)], spacing: 10) {
                // A guest can be given the terminal and the screen, never files or the browser.
                ForEach(guest ? [.terminal, .screen] : PhoneToolKind.allCases, id: \.self) { tool in
                    tile(tool)
                }
            }
            Label("peer.permissions.pending.automatic", systemImage: "info.circle")
                .font(.footnote)
                .foregroundStyle(JIKAStyle.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .phoneCard()
    }

    // Not a button: there is nothing to open until the Mac allows it.
    private func tile(_ tool: PhoneToolKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                ConnectionGlyph(systemName: tool.symbol, connected: false, size: 38)
                Spacer(minLength: 0)
                Text("peer.tool.not.allowed")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JIKAStyle.muted)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(JIKAStyle.raised, in: Capsule())
            }
            Text(verbatim: tool.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JIKAStyle.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius)
                .strokeBorder(JIKAStyle.separatorStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: tool.title))
        .accessibilityValue(Text("peer.tool.not.allowed"))
    }
}

private struct PhoneToolTileStyle: LabelStyle {
    let tool: PhoneToolKind
    var tabs: [TerminalTabInfo] = []
    var preview: ScreenThumbnailStore.Snapshot?
    let allowsInput: Bool

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if tool == .terminal && !tabs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(tabs.prefix(3)) { tab in
                            HStack(spacing: 6) {
                                Text("›").foregroundStyle(JIKAStyle.brandGreen)
                                Text(verbatim: "\(tab.number)  \(tab.title)").lineLimit(1)
                            }
                        }
                    }
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(JIKAStyle.terminalBackground)
                } else if let preview {
                    Color.black.overlay {
                        Image(decorative: preview.image, scale: 1).resizable().scaledToFit()
                    }
                } else {
                    configuration.icon
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(JIKAStyle.accentText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            LinearGradient(colors: [JIKAStyle.raised, JIKAStyle.accentSoft],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                }
            }
            .frame(height: 108)
            .overlay(alignment: .bottom) { Rectangle().fill(JIKAStyle.separator).frame(height: 1) }
            .accessibilityHidden(true)
            HStack(spacing: 9) {
                configuration.icon.foregroundStyle(JIKAStyle.accentText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: tool.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1, reservesSpace: true)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(JIKAStyle.ink)
                    caption
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13).padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JIKAStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator)
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
    }

    @ViewBuilder
    private var caption: some View {
        let access = tool.accessCaption(allowsInput: allowsInput)
        if let detail {
            // The permission always shows. The tab count or picture size joins it where the tile is wide enough.
            ViewThatFits(in: .horizontal) {
                captionLine(access + " · " + detail)
                captionLine(access)
            }
        } else {
            captionLine(access)
        }
    }

    private func captionLine(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.caption.monospacedDigit())
            .lineLimit(1, reservesSpace: true)
            .minimumScaleFactor(0.85)
            .foregroundStyle(JIKAStyle.muted)
    }

    private var detail: String? {
        if tool == .terminal, !tabs.isEmpty {
            return tabs.count == 1 ? L("terminal.tab.single") : L(.terminalTabsCount(tabs.count))
        }
        if tool == .screen, let preview {
            return "\(preview.sourceWidth) × \(preview.sourceHeight)"
        }
        return nil
    }
}

private struct PhoneGuestConfigurationError: View {
    let message: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(JIKAStyle.ink)
                    .listRowBackground(JIKAStyle.surface)
            }
            .phoneGroupedSurface()
            .navigationTitle("guest.connection.title")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.close") { dismiss() }
                }
            }
        }
    }
}

@MainActor
private struct PhoneManualGuestExchange: View {
    let model: GuestConnectionModel
    let stunURL: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PhoneQRExchangeSheet(title: L("guest.connect.action"), onClose: { dismiss() }) {
            ManualGuestViewerSteps(model: model, stunURL: stunURL)
        }
    }
}
