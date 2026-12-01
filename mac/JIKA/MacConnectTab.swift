import Combine
import SwiftUI

@MainActor
struct MacConnectTab: View {
    @ObservedObject var connections: MacConnections
    let showConnected: (OutgoingGuest) -> Void
    @State private var presentation: OutgoingGuest?
    @State private var configurationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("guest.connect.action").font(.title2.bold())
            ForEach(GuestExchangeMethod.allCases, id: \.self) { method in
                let pending = connections.guests.sessions.first {
                    $0.method == method && $0.phase != .connected && $0.phase != .ended
                }
                Button {
                    do { presentation = try connections.guests.open(method, stunURL: connections.registered.setup.configuredSTUN) }
                    catch { configurationError = error.localizedDescription }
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
            if let configurationError { Text(configurationError).foregroundStyle(JIKAStyle.danger) }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $presentation, onDismiss: connections.guests.releaseUnused) { guest in
            GuestConnectionView(hosting: false, stunURL: guest.stunURL, method: guest.method, retainedModel: guest.model)
                .onReceive(guest.model.$phase.removeDuplicates()) { phase in
                    if phase == .connected { presentation = nil; showConnected(guest) }
                }
        }
    }
}

@MainActor
struct MacOutgoingRegistrationSheet: View {
    @ObservedObject var model: SessionModel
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
                PushRegistrationForm(model: model, cameraHeight: 240, didRegister: close)
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 130)
        }
        .frame(width: 400)
        .background(JIKAStyle.canvas)
        .onDisappear { model.cancelKeyRegistration() }
    }
}

@MainActor
struct MacGuestDetail: View {
    let guest: OutgoingGuest
    let workspace: TerminalWorkspace
    let peerWindows: MacPeerWindows
    @State private var liveName: String?
    let close: () -> Void
    let openTerminal: (SessionModel, String) -> Void

    var body: some View {
        Group {
            if let terminal = guest.model.terminalSession {
                MacPeerTools(name: liveName ?? guest.name, model: terminal, files: terminal.files, browser: terminal.browser, guest: guest.model, workspace: workspace, peerWindows: peerWindows,
                             close: close, openTerminal: openTerminal, disconnect: { guest.model.stop() })
            }
        }
        .onReceive(guest.model.$phase.removeDuplicates()) { if $0 != .connected { close() } }
        .onReceive(guest.model.$peerDisplayName.removeDuplicates()) { liveName = $0 }
    }
}

@MainActor
struct MacRegisteredDetail: View {
    let link: OutgoingConnections.Link
    @ObservedObject var model: SessionModel
    let workspace: TerminalWorkspace
    let peerWindows: MacPeerWindows
    let startingLocalRoute: LocalDirectRoute?
    let close: () -> Void
    let openTerminal: (SessionModel, String) -> Void
    let disconnect: () async -> Void

    var body: some View {
        if model.phase == .connected {
            MacPeerTools(name: model.peerDisplayName ?? link.name, model: model, files: model.files, browser: model.browser, guest: nil, workspace: workspace, peerWindows: peerWindows,
                         close: close, openTerminal: openTerminal,
                         disconnect: disconnect)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Label(link.name, systemImage: "laptopcomputer")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(JIKAStyle.ink)
                if let reason = model.error { Text(reason).foregroundStyle(JIKAStyle.danger) }
                else if let progress = model.connectionProgress ?? startingLocalRoute.map({ ConnectionProgress(method: .local($0), usesSTUN: false, stage: .discovering) }) {
                    ScrollView {
                        ConnectionProgressDiagram(progress: progress, peerName: model.peerDisplayName ?? link.name)
                            .frame(maxWidth: 620)
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("peer.connection.progress")
                }
                else if model.phase == .ended || (model.phase == .idle && !model.pushBusy && !model.cloudBusy) {
                    Text("transport.connection.ended.status")
                }
                else { ProgressView(model.usesPushSignaling ? (model.pushStatus ?? model.statusText) : (model.cloudStatus ?? model.statusText)) }
                HStack {
                    Button("connection.close") { Task { await disconnect(); close() } }
                    Spacer()
                    Button("action.back", action: close).keyboardShortcut(.cancelAction)
                }
            }
            .padding(20)
            .frame(minWidth: 400)
            .background(JIKAStyle.canvas)
        }
    }
}

@MainActor
private struct MacPeerTools: View {
    let name: String
    @ObservedObject var model: SessionModel
    @ObservedObject var files: FileTransferSession
    @ObservedObject var browser: BrowserTunnelSession
    @State private var showingFiles = false
    let guest: GuestConnectionModel?
    @ObservedObject var workspace: TerminalWorkspace
    let peerWindows: MacPeerWindows
    let close: () -> Void
    let openTerminal: (SessionModel, String) -> Void
    let disconnect: () async -> Void
    @State private var guestScreenAvailable = false

    private var showsScreen: Bool { guest != nil ? guestScreenAvailable : model.remoteScreenAvailable }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        peerHeading.fixedSize(horizontal: true, vertical: false)
                        Spacer()
                        connectionActions
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        peerHeading
                        connectionActions
                    }
                }
                HStack(alignment: .top, spacing: 16) {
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
                    if files.access != .off {
                        toolCard(L("files.transfer.title"), subtitle: files.rootName,
                                 symbol: "folder", identifier: "peer.files.open") { showingFiles = true }
                    }
                    if browser.allowed {
                        toolCard(L("browser.title"), subtitle: L("browser.via.connected.mac"),
                                 symbol: "globe", identifier: "peer.browser.open") {
                            peerWindows.showBrowser(session: browser, name: name)
                        }
                    }
                    if showsScreen {
                        toolCard(L("screen.sharing.title"), subtitle: L("action.open.new.window"), symbol: "display",
                                 identifier: "peer.screen.open") {
                            peerWindows.showScreen(model: model, guest: guest, name: name)
                        }
                    }
                }
                if model.remoteTerminalAllowed && !workspace.hasRoomToOpenRemote(model) {
                    Text(.terminalTabLimitHint(TerminalTabInfo.maximumOpenTabs))
                        .font(.callout).foregroundStyle(JIKAStyle.muted)
                } else if !model.remoteTerminalAllowed && !showsScreen && files.access == .off && !browser.allowed {
                    Label("connection.mac.permission.pending", systemImage: "clock").foregroundStyle(JIKAStyle.muted)
                }
                if let guest {
                    ConnectionStatusSections(guest: guest, peerName: name, showsDetailsLink: false)
                } else {
                    ConnectionStatusSections(model: model, peerName: name, showsDetailsLink: false)
                }
            }
            .padding(.horizontal, 26).padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JIKAStyle.canvas)
        .sheet(isPresented: $showingFiles) { RemoteFileBrowser(model: model) }
        .onReceive(guest?.$remoteScreenAvailable.eraseToAnyPublisher() ?? Just(false).eraseToAnyPublisher()) {
            guestScreenAvailable = $0
        }
    }

    private var peerHeading: some View {
        HStack(spacing: 16) {
            ConnectionGlyph(systemName: "desktopcomputer", connected: true, size: 68)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).font(.system(size: 24, weight: .bold)).lineLimit(2)
                HStack(spacing: 6) {
                    Circle().fill(JIKAStyle.accent).frame(width: 6, height: 6)
                    Text("connection.active")
                    Text("·")
                    ConnectionLatencyLabel(transport: guest?.transport ?? model.transport, includePath: true)
                }
                .font(.system(size: 12)).foregroundStyle(JIKAStyle.muted)
            }
        }
    }

    private var connectionActions: some View {
        HStack(spacing: 8) {
            ConnectionDetailsButton(title: L("connection.details.title")) {
                if let guest { ConnectionDetailsView(guest: guest, peerName: name) }
                else { ConnectionDetailsView(model: model, peerName: name) }
            }
            Button("connection.disconnect", role: .destructive) { Task { await disconnect(); close() } }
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
                        .font(.system(size: 17, weight: .medium)).foregroundStyle(JIKAStyle.accentText)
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
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(JIKAStyle.separator) }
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
