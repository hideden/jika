import Combine
import SwiftUI

@MainActor
struct PhoneExchangeContent<Content: View>: View {
    let connections: OutgoingConnections
    @ObservedObject var guests: OutgoingGuests
    @ViewBuilder let content: (@escaping (GuestExchangeMethod) -> Void, @escaping () -> Void) -> Content
    @State private var presentation: PhoneExchangeRequest?

    var body: some View {
        content(openGuest) {
            presentation = PhoneExchangeRequest(destination: .registration)
        }
            .background(alignment: .bottomTrailing) {
                ZStack {
                    ForEach(guests.sessions) { session in
                        TransportView(transport: session.model.transport)
                    }
                }
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .sheet(item: $presentation, onDismiss: guests.releaseUnused) { request in
                exchange(request) { presentation = nil }
            }
            .onChange(of: presentation?.isRegistration == true) { wasRegistering, isRegistering in
                if wasRegistering && !isRegistering { connections.setup.cancelKeyRegistration() }
            }
    }

    @ViewBuilder
    private func exchange(_ request: PhoneExchangeRequest, close: @escaping () -> Void) -> some View {
        switch request.destination {
        case .registration:
            PhonePushRegistration(model: connections.setup)
        case .exchange(let session):
            PhoneGuestSheet(session: session, connections: connections, guests: guests, close: close)
        case .configurationError(let message):
            PhoneGuestConfigurationError(message: message)
        }
    }

    private func openGuest(_ method: GuestExchangeMethod) {
        guard presentation == nil else { return }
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
        case registration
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
            if phase == .connected { close() }
        }
        .alert("guest.connection.start.failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("action.close", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }
}

@MainActor
struct PhoneExchangeSections: View {
    let guests: [OutgoingGuest]
    let open: (GuestExchangeMethod) -> Void
    let showGuest: (UUID, PhonePeerTool?) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("guest.connection.title").phoneSectionHeading().padding(.leading, 4)
            ForEach(guests.filter { $0.phase == .connected }) { guest in
                PhoneGuestHomeCard(guest: guest) { showGuest(guest.id, $0) }
            }
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
            layout {
                tile(.qr, title: "qr.scan.action", hint: "qr.scan.other.screen", symbol: "qrcode.viewfinder")
                tile(.code, title: "invitation.code.title", hint: "exchange.code.placeholder", symbol: "doc.on.clipboard")
            }
            Button { open(.manual) } label: {
                HStack {
                    Text("connection.manual.connect")
                    if let pending = pending(.manual), let deadline = pending.deadline {
                        GuestExchangeCountdown(deadline: deadline, accessibilityName: "guest.connection.time.remaining",
                                               identifier: GuestExchangeMethod.manual.remainingID)
                    }
                    Image(systemName: "chevron.right").font(.caption2)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .font(.footnote)
            .foregroundStyle(JIKAStyle.muted)
            .accessibilityIdentifier(GuestExchangeMethod.manual.buttonID)
        }
    }

    private func pending(_ method: GuestExchangeMethod) -> OutgoingGuest? {
        guests.first { $0.method == method && $0.phase != .ended && $0.phase != .connected }
    }

    private func tile(_ method: GuestExchangeMethod, title: LocalizedStringKey, hint: LocalizedStringKey, symbol: String) -> some View {
        Button { open(method) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Image(systemName: symbol)
                    .symbolVariant(.none)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(JIKAStyle.ink)
                    .frame(width: 38, height: 38)
                    .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: 11))
                    .padding(.bottom, 7)
                    .accessibilityHidden(true)
                Text(title).fixedSize(horizontal: false, vertical: true).font(.subheadline.weight(.semibold)).foregroundStyle(JIKAStyle.ink)
                if let deadline = pending(method)?.deadline {
                    GuestExchangeCountdown(deadline: deadline, accessibilityName: "guest.connection.time.remaining",
                                           identifier: method.remainingID)
                } else {
                    Text(hint).fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(JIKAStyle.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .phoneCard(radius: 20)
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

    init(session: OutgoingGuest, initialTool: PhonePeerTool? = nil) {
        self.session = session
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
        .fullScreenCover(item: $tool) { selected in
            switch selected {
            case .screen:
                ScreenStreamPage(screen: session.model)
            case .terminal:
                if let terminal = session.model.terminalSession {
                    TerminalPage(model: terminal, display: terminal.terminalDisplay, peerName: displayName)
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
    @ScaledMetric(relativeTo: .body) private var toolWidth: CGFloat = 142

    var body: some View {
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
                        .accessibilityValue(Text(verbatim: files.access == .readWrite ? L("files.transfer.upload.and.download") : L("files.permission.read.only.title")))
                        .accessibilityIdentifier("peer.files.open")
                }
                if browser.allowed {
                    Button("browser.title", systemImage: "globe") { showingBrowser = true }
                        .labelStyle(PhoneToolTileStyle(tool: .browser, allowsInput: true))
                        .accessibilityIdentifier("peer.browser.open")
                }
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingFiles) { RemoteFileBrowser(model: model) }
            .fullScreenCover(isPresented: $showingBrowser) {
                RemoteBrowserView(session: browser, peerName: model.peerDisplayName ?? L("connection.remote.mac"))
            }
        } else {
            Label("guest.mac.permission.pending", systemImage: "clock")
                .font(.callout)
                .foregroundStyle(JIKAStyle.muted)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .phoneCard()
                .accessibilityIdentifier("peer.actions.waiting")
        }
    }
}

private struct PhoneToolTileStyle: LabelStyle {
    enum Tool {
        case terminal, screen, files, browser

        var title: String {
            switch self {
            case .terminal: L("terminal.title")
            case .screen: L("screen.sharing.title")
            case .files: L("files.transfer.title")
            case .browser: L("browser.title")
            }
        }
    }

    let tool: Tool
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
                    Text(verbatim: caption)
                        .font(.caption.monospacedDigit())
                        .lineLimit(1, reservesSpace: true)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(JIKAStyle.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13).padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JIKAStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22).strokeBorder(JIKAStyle.separator)
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 22))
    }
    private var caption: String {
        if tool == .browser { return L("browser.via.connected.mac") }
        if tool == .terminal {
            if tabs.isEmpty { return allowsInput ? L("control.available") : L("control.view.only") }
            return tabs.count == 1 ? L("terminal.tab.single") : L(.terminalTabsCount(tabs.count))
        }
        if tool == .files {
            return allowsInput ? "UP/DOWN" : "DOWN"
        }
        if let preview {
            return "\(preview.sourceWidth) × \(preview.sourceHeight)"
        }
        return allowsInput ? L("control.available") : L("display.title")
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
