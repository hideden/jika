import Combine
import SwiftUI

enum PhonePeerTool: String, Identifiable {
    case terminal, screen
    var id: Self { self }
}

@MainActor
struct PhoneDeviceHome: View {
    @ObservedObject var connections: OutgoingConnections
    @ObservedObject var guests: OutgoingGuests
    let addMac: () -> Void
    let openGuestExchange: (GuestExchangeMethod) -> Void
    let showPeer: (String, PhonePeerTool?) -> Void
    let showGuest: (UUID, PhonePeerTool?) -> Void
    @State private var sharedRegistration: OutgoingConnections.Target?

    var body: some View {
        let setup = connections.setup
        let targets = connections.targets.map { target in
            HomeTarget(target: target,
                       state: OutgoingDeviceState(model: connections.link(for: target.id)?.model, registered: target.registered),
                       hasPush: target.registered && setup.canConnectUsingPush(to: target.id))
        }.sorted { $0.priority < $1.priority }
        let connectedGuests = guests.sessions.filter { $0.phase == .connected }
        let firstLaunch = targets.isEmpty && guests.sessions.isEmpty && setup.personalPairing == nil
        return GeometryReader { viewport in
            ScrollView {
                homeContent(targets: targets, connectedGuests: connectedGuests, firstLaunch: firstLaunch)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                    .frame(maxWidth: 620, minHeight: viewport.size.height, alignment: .top)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(JIKAStyle.canvas)
        .refreshable { connections.refresh() }
        .sheet(isPresented: Binding(get: { setup.personalPairing != nil }, set: { presented in
            if !presented && setup.personalPairing != nil { setup.cancelPersonalPairing() }
        })) {
            if let prompt = setup.personalPairing {
                PhoneQRExchangeSheet(title: L("コードを照合"), onClose: setup.cancelPersonalPairing) {
                    PersonalPairingConfirmation(model: setup, prompt: prompt)
                }
            }
        }
        .sheet(item: $sharedRegistration) { target in
            PhoneQRExchangeSheet(title: L("\(target.name) を登録"), onClose: { sharedRegistration = nil }) {
                CloudKeyExchangeControls(model: setup, expectedPeer: target.id)
                    .disabled(setup.cloudSharingBusy)
                if let message = setup.cloudSharingStatus { Text(message).font(.callout) }
                if let message = setup.error { Text(message).font(.callout).foregroundStyle(JIKAStyle.danger) }
            }
            .onChange(of: setup.registeredPeerFingerprints.contains(target.id)) { _, registered in
                if registered { sharedRegistration = nil }
            }
        }
    }

    private func homeContent(targets: [HomeTarget], connectedGuests: [OutgoingGuest], firstLaunch: Bool) -> some View {
        let setup = connections.setup
        return VStack(alignment: .leading, spacing: 22) {
            if firstLaunch {
                welcome
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("マイ Mac").phoneSectionHeading()
                        Spacer()
                        Button(action: addMac) { Label("追加", systemImage: "plus") }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(JIKAStyle.accentText)
                            .frame(minHeight: 44)
                            .accessibilityLabel("接続先の Mac を追加")
                            .accessibilityIdentifier("phone.push.add")
                    }
                    .padding(.horizontal, 4)
                    VStack(spacing: 10) {
                        ForEach(connectedGuests) { guest in
                            PhoneGuestHomeCard(guest: guest) { showGuest(guest.id, $0) }
                        }
                        ForEach(targets.filter { $0.state == .connected }) { target in
                            if let link = connections.link(for: target.id) {
                                VStack(spacing: 0) {
                                    deviceButton(target)
                                    PhoneQuickTools(model: link.model, files: link.model.files, browser: link.model.browser, screenAvailable: link.model.remoteScreenAvailable,
                                                    screenID: "peer.screen.open") { showPeer(target.id, $0) }
                                }
                                .phoneCard()
                            }
                        }
                        let otherTargets = targets.filter { $0.state != .connected }
                        if !otherTargets.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(Array(otherTargets.enumerated()), id: \.element.id) { index, target in
                                    if index > 0 { Rectangle().fill(JIKAStyle.separator).frame(height: 1) }
                                    deviceButton(target)
                                }
                            }
                            .phoneCard()
                        }
                    }
                }
                PhoneExchangeSections(guests: guests.sessions, open: openGuestExchange)
            }
            if let reason = setup.identityError {
                VStack(alignment: .leading, spacing: 8) {
                    Label(reason, systemImage: "exclamationmark.circle")
                    Button("端末の鍵を読み込み直す") { setup.loadIdentity() }
                }
                .font(.callout)
            }
            if let message = setup.error {
                Label(message, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(JIKAStyle.danger)
            } else if let message = setup.personalDeviceStatus {
                Label(message, systemImage: "icloud").font(.footnote).foregroundStyle(JIKAStyle.muted)
            }
            if !firstLaunch {
                Spacer(minLength: 0)
                Button { connections.refresh() } label: {
                    Text("下に引いて更新")
                        .font(.caption)
                        .foregroundStyle(JIKAStyle.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("端末一覧を更新")
                .accessibilityIdentifier("pair.personal.refresh")
            }
        }
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: L("あなたの Mac"), state: .waiting)
                .padding(.bottom, 16)
            Text("Mac に、じかにつなぐ。")
                .font(.title.bold())
                .foregroundStyle(JIKAStyle.ink)
                .accessibilityAddTraits(.isHeader)
            Text("画面共有とターミナル。通信は端末どうしで直接。")
                .font(.subheadline)
                .foregroundStyle(JIKAStyle.muted)
                .lineSpacing(3)
                .padding(.bottom, 12)
            Button(action: addMac) {
                Text("Mac を追加").frame(maxWidth: .infinity)
            }
                .buttonStyle(JIKAPrimaryButtonStyle())
                .accessibilityIdentifier("phone.push.add")
            Button { openGuestExchange(.qr) } label: {
                Text("ゲストとして接続").frame(maxWidth: .infinity)
            }
                .buttonStyle(JIKASecondaryButtonStyle())
                .accessibilityIdentifier("offer.qr.create")
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "icloud").accessibilityHidden(true)
                Text("iCloud にサインインすると、自分の Mac が自動で並びます。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote)
            .foregroundStyle(JIKAStyle.muted)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 12)
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(JIKAStyle.separator) }
            .padding(.top, 2)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 7)
        .padding(.top, 52)
    }

    private struct HomeTarget: Identifiable {
        let target: OutgoingConnections.Target
        let state: OutgoingDeviceState
        let hasPush: Bool
        var id: String { target.id }
        var offline: Bool { state == .ready && !target.canConnectUsingCloud && !hasPush }
        var priority: Int { offline ? OutgoingDeviceState.unregistered.rawValue + 1 : state.rawValue }
    }

    @ViewBuilder
    private func deviceButton(_ item: HomeTarget) -> some View {
        let target = item.target
        let state = item.state
        let offline = item.offline
        let source: String? = switch state {
        case .connected: connections.link(for: target.id)?.model.usesPushSignaling == true ? L("プッシュ通知") : "iCloud"
        case .ready where target.canConnectUsingCloud:
            item.hasPush && connections.setup.preferredOutgoingSignaling(for: target.id) == .push ? L("プッシュ通知") : "iCloud"
        case .ready where item.hasPush: L("プッシュ通知")
        default: nil
        }
        let row = Button {
            switch state {
            case .connected, .working: showPeer(target.id, nil)
            case .ready: open(connections.connect(to: target.id))
            case .unregistered:
                Task {
                    if await connections.register(target) == .shared { sharedRegistration = target }
                }
            }
        } label: {
            PhoneDeviceRow(name: target.name, state: state, source: source, offline: offline)
        }
        .buttonStyle(.plain)
        .disabled(offline || (state == .unregistered && !connections.canRegister))
        .accessibilityLabel(Text(verbatim: target.name))
        .accessibilityValue(Text(verbatim: [offline ? L("オフライン") : state.title, source].compactMap { $0 }.formatted(.list(type: .and, width: .standard))))
        .accessibilityIdentifier("phone.device.row")
        if state == .ready && target.canConnectUsingCloud && item.hasPush {
            row.contextMenu {
                Button("iCloud で接続") { open(connections.connectUsingCloud(to: target.id)) }
                Button("プッシュ通知で接続") { open(connections.connectUsingPush(to: target.id)) }
            }
            .accessibilityAction(named: "iCloud で接続") { open(connections.connectUsingCloud(to: target.id)) }
            .accessibilityAction(named: "プッシュ通知で接続") { open(connections.connectUsingPush(to: target.id)) }
        } else { row }
    }

    private func open(_ link: OutgoingConnections.Link?) {
        if let link { showPeer(link.id, nil) }
    }
}

// Names are a presentation hint only. Unknown models use the generic display symbol.
func phoneMacSymbol(for displayName: String) -> String {
    displayName.localizedCaseInsensitiveContains("MacBook") ? "laptopcomputer" : "display"
}

private struct PhoneDeviceRow: View {
    let name: String
    let state: OutgoingDeviceState
    let source: String?
    var offline = false
    var body: some View {
        HStack(spacing: 12) {
            ConnectionGlyph(systemName: phoneMacSymbol(for: name), connected: state == .connected, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(JIKAStyle.ink)
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                        .background {
                            if state == .connected { Circle().fill(JIKAStyle.accentSoft).padding(-3) }
                        }
                    Text(verbatim: [status, source].compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote)
                        .foregroundStyle(JIKAStyle.muted)
                }
            }
            Spacer(minLength: 3)
            if state == .unregistered || (state == .ready && !offline) {
                Text(verbatim: state == .ready ? L("接続") : L("登録"))
                    .font(.subheadline.bold())
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(JIKAStyle.primaryButtonInk)
                    .padding(.horizontal, 16).frame(minHeight: 32)
                    .background(JIKAStyle.primaryButtonFill, in: Capsule())
                    .overlay { Capsule().strokeBorder(JIKAStyle.accentLine).allowsHitTesting(false) }
            } else if !offline {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JIKAStyle.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .opacity(offline ? 0.55 : 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    private var status: String {
        switch state {
        case .connected: L("接続中")
        case .ready: offline ? L("オフライン") : L("登録済み")
        case .working: L("接続準備中")
        case .unregistered: L("登録すると使えます")
        }
    }
    private var statusColor: Color {
        switch state {
        case .connected: JIKAStyle.accent
        case .working, .unregistered: JIKAStyle.warning
        case .ready: offline ? JIKAStyle.tertiary : JIKAStyle.accent
        }
    }
}

@MainActor
private struct PhoneGuestHomeCard: View {
    let guest: OutgoingGuest
    let open: (PhonePeerTool?) -> Void
    @State private var screenAvailable = false
    var body: some View {
        VStack(spacing: 0) {
            Button { open(nil) } label: {
                PhoneDeviceRow(name: guest.name, state: .connected, source: L("ゲスト · \(guest.method.sourceTitle)"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(guest.method.connectedID)
            if let terminal = guest.model.terminalSession {
                PhoneQuickTools(model: terminal, files: terminal.files, browser: terminal.browser, screenAvailable: screenAvailable, screenID: "guest.screen.open", open: open)
            }
        }
        .phoneCard()
        .onReceive(guest.model.$remoteScreenAvailable.removeDuplicates()) { screenAvailable = $0 }
    }
}

@MainActor
private struct PhoneQuickTools: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var files: FileTransferSession
    @ObservedObject var browser: BrowserTunnelSession
    @State private var showingBrowser = false
    @State private var showingFiles = false
    let screenAvailable: Bool
    let screenID: String
    let open: (PhonePeerTool) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let count = [model.remoteTerminalAllowed, screenAvailable, files.access != .off, browser.allowed].filter { $0 }.count
        if count > 0 {
            let columns = typeSize.isAccessibilitySize ? 1 : (count == 4 ? 2 : count)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                if model.remoteTerminalAllowed {
                    TerminalLaunchButton(model: model) { open(.terminal) }
                        .labelStyle(PhoneQuickToolStyle(title: "ターミナル"))
                }
                if screenAvailable {
                    Button("画面共有", systemImage: "display") { open(.screen) }
                        .labelStyle(PhoneQuickToolStyle(title: "画面共有"))
                        .accessibilityIdentifier(screenID)
                }
                if files.access != .off {
                    Button("ファイル転送", systemImage: "folder") { showingFiles = true }
                        .labelStyle(PhoneQuickToolStyle(title: "ファイル転送"))
                        .accessibilityIdentifier("peer.files.open")
                }
                if browser.allowed {
                    Button("ブラウザ", systemImage: "globe") { showingBrowser = true }
                        .labelStyle(PhoneQuickToolStyle(title: "ブラウザ"))
                        .accessibilityIdentifier("peer.browser.open")
                }
            }
            .sheet(isPresented: $showingFiles) { RemoteFileBrowser(model: model) }
            .fullScreenCover(isPresented: $showingBrowser) {
                RemoteBrowserView(session: browser, peerName: model.peerDisplayName ?? L("接続先の Mac"))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.top, 2)
            .padding(.bottom, 14)
        }
    }
}

private struct PhoneQuickToolStyle: LabelStyle {
    let title: LocalizedStringKey
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            Text(title)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(JIKAStyle.accentText)
        .padding(.horizontal, 4).padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(JIKAStyle.accentLine).allowsHitTesting(false) }
    }
}

extension View {
    func phoneCard(radius: CGFloat = JIKAStyle.cardRadius) -> some View {
        background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(JIKAStyle.separator, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }

    func phoneSectionHeading() -> some View {
        font(.footnote.weight(.semibold))
            .foregroundStyle(JIKAStyle.muted)
            .accessibilityAddTraits(.isHeader)
    }
}
