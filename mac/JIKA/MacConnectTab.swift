import Combine
import SwiftUI

@MainActor
struct MacConnectTab: View {
    @ObservedObject var connections: MacConnections
    let open: (GuestExchangeMethod) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("guest.connect.action").font(.title2.bold())
            ForEach(GuestExchangeMethod.allCases.filter { $0.isEnabled(in: connections.registered.setup.cloudPreferences) }, id: \.self) { method in
                let pending = connections.guests.sessions.first {
                    $0.method == method && $0.phase != .connected && $0.phase != .ended
                }
                Button {
                    open(method)
                } label: {
                    HStack(spacing: 12) {
                        ConnectionGlyph(systemName: method.symbol, tint: JIKAStyle.accentText)
                        Text(pending == nil ? method.startTitle : method.continueTitle).fontWeight(.semibold)
                        Spacer()
                        if let deadline = pending?.deadline {
                            GuestExchangeCountdown(deadline: deadline, accessibilityName: "guest.connection.time.remaining",
                                                   identifier: method.remainingID)
                        }
                        Image(systemName: "chevron.right").foregroundStyle(JIKAStyle.muted)
                    }
                    .padding(14).dashboardSurface()
                }
                .buttonStyle(.plain).accessibilityIdentifier(method.buttonID)
            }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

@MainActor
struct MacOutgoingRegistrationSheet: View {
    @ObservedObject var model: SessionModel
    var initialMethod: KeyRegistrationMethod? = nil
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ConnectionGlyph(systemName: "qrcode.viewfinder", tint: JIKAStyle.accent)
                Text("device.add.mac").font(.title3.weight(.semibold))
                Spacer()
                Button("action.close", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(16)
            .background(JIKAStyle.surface)
            Divider()
            VStack(spacing: 12) {
                PushRegistrationForm(model: model, cameraHeight: 240, initialMethod: initialMethod, didRegister: close)
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 130)
        }
        .frame(width: 400)
        .background(JIKAStyle.canvas)
    }
}

@MainActor
struct MacGuestDetail: View {
    let guest: OutgoingGuest
    let workspace: TerminalWorkspace
    let showWorkspace: () -> Void
    @State private var liveName: String?
    let close: () -> Void
    let openTerminal: (SessionModel, String) -> Void

    var body: some View {
        Group {
            if let terminal = guest.model.terminalSession {
                MacPeerTools(name: liveName ?? guest.name, model: terminal, files: terminal.files, browser: terminal.browser, guest: guest.model, workspace: workspace, showWorkspace: showWorkspace,
                             openTerminal: openTerminal, disconnect: { guest.model.stop(); close() })
            }
        }
        .onReceive(guest.model.$phase.removeDuplicates()) { if $0 != .connected { close() } }
        .onReceive(guest.model.$peerDisplayName.removeDuplicates()) { liveName = $0 }
    }
}

extension OutgoingConnections {
    func showsConnectionDetail(for link: Link) -> Bool {
        let model = link.model
        return isStartingConnection(to: link.id) || model.cloudBusy || model.pushBusy || model.error != nil ||
            (model.phase != .idle && model.phase != .ended)
    }
}

@MainActor
struct MacRegisteredDetail: View {
    let link: OutgoingConnections.Link
    @ObservedObject var model: SessionModel
    @ObservedObject var connections: OutgoingConnections
    let mcpControls: MCPDeviceControls?
    let workspace: TerminalWorkspace
    let showWorkspace: () -> Void
    let openTerminal: (SessionModel, String) -> Void
    let disconnect: () async -> Void
    var canRetry = true
    var retry: (() -> Void)? = nil
    private var starting: Bool { connections.isStartingConnection(to: link.id) }

    // A failed attempt can start again only once the session has stopped working on it.
    private var offersRetry: Bool {
        retry != nil && model.error != nil && !starting && (model.phase == .idle || model.phase == .ended)
            && !model.cloudBusy && !model.pushBusy
    }

    var body: some View {
        if model.phase == .connected {
            MacPeerTools(name: model.peerDisplayName ?? link.name, model: model, files: model.files, browser: model.browser, guest: nil, mcpControls: mcpControls, connections: connections, workspace: workspace, showWorkspace: showWorkspace,
                         openTerminal: openTerminal,
                         disconnect: disconnect)
        } else {
            MacPeerDetailPage(name: link.name, status: model.error == nil || starting ? "connection.state.connecting" : "connection.failed.status",
                              showsConnectionCard: true) {
                HStack(spacing: 8) {
                    if offersRetry {
                        Button { retry?() } label: { Label("connection.retry", systemImage: "arrow.clockwise") }
                            .buttonStyle(JIKAPrimaryButtonStyle(toolbar: true))
                            .disabled(!canRetry)
                            .accessibilityIdentifier("peer.retry")
                    }
                    Button("connection.close") { Task { await disconnect() } }
                        .buttonStyle(MacDashboardToolbarButton())
                }
                if offersRetry && !canRetry {
                    MacDisabledReason(message: L("connection.route.none"))
                }
                if let reason = model.error, !starting {
                    Text(reason).foregroundStyle(JIKAStyle.danger)
                    if model.connectionRejectionReason == nil && canRetry {
                        NATDiagnosticButton()
                    }
                } else if let progress = connections.displayedProgress(for: link) {
                    ConnectionProgressDiagram(progress: progress, peerName: model.peerDisplayName ?? link.name)
                        .frame(maxWidth: 620).frame(maxWidth: .infinity)
                        .accessibilityIdentifier("peer.connection.progress")
                } else {
                    ProgressView(model.usesServerSignaling ? model.statusText :
                        (model.usesPushSignaling ? (model.pushStatus ?? model.statusText) : (model.cloudStatus ?? model.statusText)))
                }
            } content: {
                PeerConnectionRoutes(connections: connections, fingerprint: link.id)
                mcpControls
            }
        }
    }
}

@MainActor
private struct MacPeerTools: View {
    let name: String
    @ObservedObject var model: SessionModel
    @ObservedObject var files: FileTransferSession
    @ObservedObject var browser: BrowserTunnelSession
    let guest: GuestConnectionModel?
    var mcpControls: MCPDeviceControls? = nil
    var connections: OutgoingConnections? = nil
    @ObservedObject var workspace: TerminalWorkspace
    let showWorkspace: () -> Void
    let openTerminal: (SessionModel, String) -> Void
    let disconnect: () async -> Void
    @State private var guestScreenAvailable = false

    private var showsScreen: Bool { guest != nil ? guestScreenAvailable : model.remoteScreenAvailable }

    var body: some View {
        MacPeerDetailPage(name: name, status: "connection.active",
                          transport: guest?.transport ?? model.transport, relayed: model.usingTURN,
                          showsConnectionCard: guest == nil) {
            connectionActions
        } content: {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], alignment: .leading, spacing: 12) {
                if model.remoteTerminalAllowed {
                    let hasRoom = workspace.hasRoomToOpenRemote(model)
                    toolCard(L("terminal.title"), subtitle: L("terminal.open.new.tab"), symbol: "terminal",
                             identifier: "peer.terminal.open") {
                        guard workspace.hasRoomToOpenRemote(model) else { return }
                        GuestDiagnostics.record("viewer.terminal.tapped")
                        openTerminal(model, name)
                    }
                    .disabled(!hasRoom || !model.canOpenRemoteTerminal || !model.terminalChannelReady)
                }
                if showsScreen {
                    toolCard(L("screen.sharing.title"), subtitle: L("terminal.open.new.tab"), symbol: "display",
                             identifier: "peer.screen.open") {
                        openTool(.screen)
                    }
                }
                if files.access != .off {
                    toolCard(L("files.transfer.title"), subtitle: files.sharedFolders.count > 1 ? L("files.folder.shared") : files.rootName,
                             symbol: "folder", identifier: "peer.files.open") { openTool(.files) }
                }
                if browser.allowed {
                    toolCard(L("browser.title"), subtitle: L("browser.via.connected.mac"),
                             symbol: "globe", identifier: "peer.browser.open") {
                        openTool(.browser)
                    }
                }
            }
            if model.remoteTerminalAllowed && !workspace.hasRoomToOpenRemote(model) {
                Text(.terminalTabLimitHint(TerminalTabInfo.maximumOpenTabs))
                    .font(.callout).foregroundStyle(JIKAStyle.muted)
            } else if !model.remoteTerminalAllowed && !showsScreen && files.access == .off && !browser.allowed {
                Label("connection.mac.permission.pending", systemImage: "clock").foregroundStyle(JIKAStyle.muted)
            }
            mcpControls
            if let connections, let peer = model.peerFingerprint {
                PeerConnectionRoutes(connections: connections, fingerprint: peer)
            }
            if let guest {
                ConnectionStatusSections(guest: guest, peerName: name, showsDetailsLink: false)
            } else {
                ConnectionStatusSections(model: model, peerName: name, showsDetailsLink: false)
            }
        }
        .onReceive(guest?.$remoteScreenAvailable.eraseToAnyPublisher() ?? Just(false).eraseToAnyPublisher()) {
            guestScreenAvailable = $0
        }
    }

    private func openTool(_ kind: MacPeerToolTab.Kind) {
        if let tab = workspace.openTool(kind, for: .init(session: model, name: name, guest: guest)),
           workspace.selectedTabID == tab.id {
            showWorkspace()
        }
    }

    private var connectionActions: some View {
        HStack(spacing: 8) {
            ConnectionDetailsButton(title: L("connection.details.title")) {
                if let guest { ConnectionDetailsView(guest: guest, peerName: name) }
                else { ConnectionDetailsView(model: model, peerName: name) }
            }
            Button("connection.disconnect", role: .destructive) { Task { await disconnect() } }
                .accessibilityIdentifier("peer.disconnect")
        }
        .buttonStyle(MacDashboardToolbarButton()).fixedSize()
    }

    private func toolCard(_ title: String, subtitle: String, symbol: String,
                          identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if symbol == "terminal", !model.remoteTerminalTabs.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(model.remoteTerminalTabs.prefix(4))) { tab in
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right").foregroundStyle(JIKAStyle.brandGreen)
                                    Text(verbatim: "\(tab.number)  \(tab.title)").lineLimit(1).foregroundStyle(.white)
                                }
                            }
                        }
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else if symbol == "display", let screen = guest ?? model.registeredScreen {
                        MacScreenPreview(screen: screen)
                    } else {
                        MacToolGlyph(symbol: symbol)
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 150).clipped()
                .background(JIKAStyle.terminalBackground)
                Divider()
                HStack(spacing: 9) {
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(JIKAStyle.accentText)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(JIKAStyle.ink)
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(JIKAStyle.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 13).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity)
            .background(JIKAStyle.surface)
            .clipShape(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
            .overlay { RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator) }
        }
        .buttonStyle(.plain).accessibilityIdentifier(identifier)
    }

}

private struct MacToolGlyph: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).font(.system(size: 32, weight: .light)).foregroundStyle(JIKAStyle.brandGreen)
    }
}

@MainActor
private struct MacScreenPreview: View {
    let screen: GuestConnectionModel
    @State private var frame: CGImage?
    var body: some View {
        Group {
            if let frame {
                Image(decorative: frame, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else { MacToolGlyph(symbol: "display") }
        }
        .onReceive(screen.$receivedImage.throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)) {
            frame = $0
        }
        .accessibilityHidden(true)
    }
}
