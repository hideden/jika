import Combine
import SwiftUI

typealias PhonePeerTool = ViewerResumeTarget.Tool

extension ViewerResumeTarget.Tool: Identifiable {
    var id: Self { self }
}

/// Why the registration buttons are disabled, so the home screen can say so beside them.
enum PhoneRegistrationBlocker: Equatable {
    case pushRouteOff, cloudDevices, busy

    /// The cause the user can fix comes first.
    static func current(canSetUpPush: Bool, pushRouteEnabled: Bool, cloudExchangeActive: Bool) -> Self? {
        if canSetUpPush { return nil }
        if !pushRouteEnabled { return .pushRouteOff }
        return cloudExchangeActive ? .cloudDevices : .busy
    }

    @MainActor
    static func current(for setup: SessionModel) -> Self? {
        current(canSetUpPush: setup.canUseRegistrationInvite,
                pushRouteEnabled: setup.isConnectionRouteEnabled(.apns) || setup.isConnectionRouteEnabled(.signaling),
                cloudExchangeActive: setup.personalDiscoveryBusy || setup.personalPairing != nil)
    }

    var message: String {
        switch self {
        case .pushRouteOff: L("home.registration.blocked.push")
        case .cloudDevices: L("home.registration.blocked.cloud")
        case .busy: L("home.registration.blocked.busy")
        }
    }

    var symbol: String {
        switch self {
        case .pushRouteOff: "bell.slash"
        case .cloudDevices: "icloud"
        case .busy: "hourglass"
        }
    }
}

@MainActor
struct PhoneDeviceHome: View {
    @ObservedObject var connections: OutgoingConnections
    @ObservedObject var guests: OutgoingGuests
    let addMac: (KeyRegistrationMethod) -> Void
    let openGuestExchange: (GuestExchangeMethod) -> Void
    let showPeer: (String, PhonePeerTool?) -> Void
    let showGuest: (UUID, PhonePeerTool?) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(HotspotDirectConnectionPreference.key) private var hotspotEnabled = true
    @ObservedObject private var lan = LANConnectionMonitor.shared
    @State private var localRoute: LocalDirectRoute?

    var body: some View {
        let setup = connections.setup
        let targets = connections.targets.map { target in
            HomeTarget(target: target,
                       state: connections.startingLocalRoute(target.id) != nil ? .working :
                           OutgoingDeviceState(model: connections.link(for: target.id)?.model, registered: target.registered),
                       localRoute: target.registered ? localRoute : nil,
                       canCheckLAN: target.registered && connections.canCheckLAN,
                       hasServer: target.registered && setup.canConnectUsingServer(to: target.id),
                       hasPush: target.registered && setup.routeState(.apns, for: target.id) == .configured)
        }.sorted { $0.priority < $1.priority }
        return ScrollView {
            homeContent(targets: targets)
                .frame(maxWidth: 620, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
        }
        .background(JIKAStyle.canvas)
        .refreshable {
            await lan.refresh()
            localRoute = connections.availableLocalRoutes.first
            connections.refresh()
        }
        .onChange(of: lan.allowedInterfaces) { _, _ in localRoute = connections.availableLocalRoutes.first }
        .task(id: scenePhase == .active && hotspotEnabled) {
            localRoute = connections.availableLocalRoutes.first
            guard scenePhase == .active, hotspotEnabled else { return }
            // A tethered Mac can join or leave without changing the phone's default cellular path.
            while !Task.isCancelled {
                localRoute = connections.availableLocalRoutes.first
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .sheet(isPresented: Binding(get: { setup.personalPairing != nil }, set: { presented in
            if !presented && setup.personalPairing != nil { setup.cancelPersonalPairing() }
        })) {
            if let prompt = setup.personalPairing {
                PhoneQRExchangeSheet(title: L("exchange.codes.compare"), onClose: setup.cancelPersonalPairing) {
                    PersonalPairingConfirmation(model: setup, prompt: prompt)
                }
            }
        }
    }

    private func homeContent(targets: [HomeTarget]) -> some View {
        let setup = connections.setup
        let guestMethods = GuestExchangeMethod.allCases.filter { $0.isEnabled(in: setup.cloudPreferences) }
        // The empty state carries its own registration buttons.
        let showsRegistration = !targets.isEmpty || guests.sessions.contains { $0.phase == .connected }
        return VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("connection.connect.mac").phoneSectionHeading()
                    Spacer(minLength: 0)
                    if setup.isConnectionRouteEnabled(.icloud) {
                        Button { connections.refresh() } label: {
                            Image(systemName: "arrow.clockwise")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(JIKAStyle.accentText)
                        .accessibilityLabel("device.refresh")
                        .accessibilityIdentifier("pair.personal.refresh")
                    }
                }
                deviceList(targets)
                if let reason = setup.identityError {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(reason, systemImage: "exclamationmark.circle")
                        Button("pairing.device.keys.reload") { setup.loadIdentity() }
                    }
                    .font(.callout)
                }
                if let message = setup.error {
                    Label(message, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(JIKAStyle.danger)
                } else if let message = setup.personalDeviceStatus {
                    Label(message, systemImage: "icloud").font(.footnote).foregroundStyle(JIKAStyle.muted)
                } else if !showsRegistration, setup.isConnectionRouteEnabled(.icloud) {
                    Label("home.empty.cloud.hint", systemImage: "icloud").font(.footnote).foregroundStyle(JIKAStyle.muted)
                        .padding(.horizontal, 6)
                }
            }
            if showsRegistration || !guestMethods.isEmpty {
                VStack(spacing: 0) {
                    if showsRegistration { registrationDisclosure }
                    if showsRegistration && !guestMethods.isEmpty { Divider().padding(.leading, 14) }
                    if !guestMethods.isEmpty {
                        PhoneGuestConnectionMethods(methods: guestMethods, guests: guests.sessions, open: openGuestExchange)
                    }
                }
                .phoneCard()
            }
        }
    }

    private var emptyState: some View {
        let blocker = PhoneRegistrationBlocker.current(for: connections.setup)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(JIKAStyle.accentText)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("home.empty.title")
                        .font(.title3.bold())
                        .foregroundStyle(JIKAStyle.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text("home.empty.summary")
                        .font(.subheadline)
                        .foregroundStyle(JIKAStyle.muted)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                emptyStep(1, Text("home.empty.step.open")) {
                    Link(destination: JIKALinks.site(for: locale)) {
                        HStack(spacing: 4) {
                            Text("home.empty.get.mac")
                            Image(systemName: "arrow.up.forward")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(JIKAStyle.accentText)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("home.empty.getMac")
                }
                Divider().padding(.leading, 40)
                emptyStep(2, Text("home.empty.step.show"))
                Divider().padding(.leading, 40)
                emptyStep(3, Text(.homeEmptyStepScan(DeviceConnectionDiagram.localDeviceModel)))
            }
            VStack(spacing: 10) {
                Button { addMac(.qr) } label: {
                    Label("qr.code.scan", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                }
                .buttonStyle(JIKAPrimaryButtonStyle())
                .accessibilityIdentifier("phone.push.add")
                Button { addMac(.code) } label: {
                    Label("invitation.code.enter", systemImage: "ticket").frame(maxWidth: .infinity)
                }
                .buttonStyle(JIKASecondaryButtonStyle())
            }
            .disabled(blocker != nil)
            if let blocker { registrationBlockerNote(blocker) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .phoneCard()
    }

    private func registrationBlockerNote(_ blocker: PhoneRegistrationBlocker) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: blocker.message)
                    .foregroundStyle(JIKAStyle.muted)
                    .accessibilityIdentifier("phone.push.add.blocked")
                if blocker == .pushRouteOff {
                    NavigationLink {
                        PhoneSettings(connections: connections)
                    } label: {
                        Text("settings.open")
                            .fontWeight(.semibold)
                            .foregroundStyle(JIKAStyle.accentText)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("phone.push.add.settings")
                }
            }
        } icon: {
            Image(systemName: blocker.symbol)
                .foregroundStyle(JIKAStyle.muted)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyStep(_ number: Int, _ title: Text) -> some View {
        emptyStep(number, title) { EmptyView() }
            .padding(.bottom, 10)
    }

    // A link under the title brings its own 44-point row, which stands in for the bottom padding.
    private func emptyStep<Accessory: View>(_ number: Int, _ title: Text,
                                            @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(verbatim: String(number))
                .font(.footnote.monospacedDigit().weight(.semibold))
                .foregroundStyle(JIKAStyle.ink)
                .padding(.horizontal, 6)
                .frame(minWidth: 26, minHeight: 26)
                .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.smallRadius))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                title
                    .font(.callout)
                    .foregroundStyle(JIKAStyle.ink)
                accessory()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 10)
    }

    @ViewBuilder
    private func deviceList(_ targets: [HomeTarget]) -> some View {
        let connectedGuests = guests.sessions.filter { $0.phase == .connected }
        if targets.isEmpty && connectedGuests.isEmpty {
            emptyState
        } else {
            ForEach(targets.filter { $0.state == .connected }) { target in
                if let link = connections.link(for: target.id) {
                    VStack(spacing: 0) {
                        deviceRow(target)
                        PhoneQuickTools(model: link.model, files: link.model.files, browser: link.model.browser, screenAvailable: link.model.remoteScreenAvailable,
                                        screenID: "peer.screen.open") { showPeer(target.id, $0) }
                    }
                    .phoneCard()
                }
            }
            ForEach(connectedGuests) { guest in
                PhoneGuestHomeCard(guest: guest) { showGuest(guest.id, $0) }
            }
            let otherTargets = targets.filter { $0.state != .connected }
            if !otherTargets.isEmpty {
                VStack(spacing: 0) {
                    ForEach(otherTargets) { target in
                        if target.id != otherTargets.first?.id { Divider().padding(.leading, 16) }
                        deviceRow(target)
                    }
                }
                .phoneCard()
            }
        }
    }

    private var registrationDisclosure: some View {
        let canRegister = connections.setup.canUseRegistrationInvite
        return DisclosureGroup {
            VStack(spacing: 0) {
                registrationRow("qr.code.scan", icon: "qrcode.viewfinder", method: .qr)
                Divider()
                registrationRow("invitation.code.enter", icon: "ticket", method: .code)
            }
            .padding(.bottom, 4)
        } label: {
            Label("connection.connect.new.mac", systemImage: "plus")
                .font(.callout.weight(.semibold))
                .foregroundStyle(JIKAStyle.ink)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityIdentifier("phone.push.add")
        }
        .padding(.horizontal, 14)
        .disabled(!canRegister)
        .opacity(canRegister ? 1 : 0.45)
    }

    private func registrationRow(_ title: LocalizedStringKey, icon: String, method: KeyRegistrationMethod) -> some View {
        Button { addMac(method) } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JIKAStyle.ink)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private struct HomeTarget: Identifiable {
        let target: OutgoingConnections.Target
        let state: OutgoingDeviceState
        let localRoute: LocalDirectRoute?
        let canCheckLAN: Bool
        let hasServer: Bool
        let hasPush: Bool
        var id: String { target.id }
        var needsRoute: Bool { state == .ready && localRoute == nil && !canCheckLAN && !target.canConnectUsingCloud && !hasPush && !hasServer }
        var priority: Int { state.rawValue }
    }

    private func deviceRow(_ item: HomeTarget) -> some View {
        HStack(spacing: 0) {
            if !item.needsRoute { deviceButton(item) }
            if item.target.registered {
                PhoneDeviceDetailsLink(connections: connections, name: item.target.name, fingerprint: item.id,
                                       inactiveReason: item.needsRoute ? connections.setup.inactiveRouteLabel(for: item.id) : nil)
                    .buttonStyle(.plain)
                    .foregroundStyle(JIKAStyle.accentText)
                    .padding(.trailing, 6)
            }
        }
    }

    @ViewBuilder
    private func deviceButton(_ item: HomeTarget) -> some View {
        let target = item.target
        let state = item.state
        let source: String? = switch state {
        case .connected where connections.link(for: target.id)?.model.usesLocalSignaling == true: connections.link(for: target.id)?.model.localDirectRoute?.title
        case .connected where connections.link(for: target.id)?.model.usesServerSignaling == true: L("signal.server.short")
        case .connected: connections.link(for: target.id)?.model.usesPushSignaling == true ? L("connection.push.title") : "iCloud"
        case .ready where item.localRoute != nil: item.localRoute?.title
        case .ready where item.hasServer: L("signal.server.short")
        case .ready where target.canConnectUsingCloud:
            item.hasPush && connections.setup.preferredOutgoingSignaling(for: target.id) == .push ? L("connection.push.title") : "iCloud"
        case .ready where item.hasPush: L("connection.push.title")
        case .ready where item.canCheckLAN: L("connection.lan.check")
        default: nil
        }
        let rowLabel = PhoneDeviceRow(name: target.name, state: state, source: source,
                                      transport: state == .connected ? connections.link(for: target.id)?.model.transport : nil)
        let row = Button {
            switch state {
            case .connected, .working: showPeer(target.id, nil)
            case .ready: open(connections.connect(to: target.id))
            case .unregistered:
                Task { await connections.register(target) }
            }
        } label: {
            rowLabel
        }
        .buttonStyle(.plain)
        .disabled(state == .unregistered && !connections.canRegister)
        .accessibilityLabel(Text(verbatim: target.name))
        .accessibilityValue(Text(verbatim: [rowLabel.status, source].compactMap { $0 }.formatted(.list(type: .and, width: .standard))))
        .accessibilityIdentifier("phone.device.row")
        if state == .ready && (item.hasServer || (target.canConnectUsingCloud && item.hasPush)) {
            row.contextMenu { routeActions(item) }
                .accessibilityActions { routeActions(item) }
        } else { row }
    }

    @ViewBuilder private func routeActions(_ item: HomeTarget) -> some View {
        let target = item.target
        if item.hasServer {
            Button("signal.connect.action") { open(connections.connectUsingServer(to: target.id)) }
        }
        if target.canConnectUsingCloud {
            Button("cloud.connect.action") { open(connections.connectUsingCloud(to: target.id)) }
        }
        if item.hasPush {
            Button("connection.push.connect") { open(connections.connectUsingPush(to: target.id)) }
        }
    }

    private func open(_ link: OutgoingConnections.Link?) {
        if let link { showPeer(link.id, nil) }
    }
}

// Names are a presentation hint only. Unknown models use the generic display symbol.
func phoneMacSymbol(for displayName: String) -> String {
    displayName.localizedCaseInsensitiveContains("MacBook") ? "laptopcomputer" : "display"
}

@MainActor
struct PhoneDeviceDetailsLink: View {
    let connections: OutgoingConnections
    let name: String
    let fingerprint: String

    var inactiveReason: String? = nil

    var body: some View {
        NavigationLink {
            PhoneRegisteredDeviceSettings(connections: connections, name: name, fingerprint: fingerprint)
        } label: {
            HStack(spacing: 0) {
                if let inactiveReason {
                    PhoneDeviceRow(name: name, state: .ready, source: nil, inactiveReason: inactiveReason)
                }
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(.deviceDetailsNamed(name)))
        .accessibilityValue(Text(verbatim: inactiveReason ?? ""))
        .accessibilityIdentifier("phone.device.details")
    }
}

private struct PhoneDeviceRow: View {
    let name: String
    let state: OutgoingDeviceState
    let source: String?
    var inactiveReason: String? = nil
    var symbol: String? = nil
    var transport: Transport? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var preferredTextWidth: CGFloat = 130
    @ScaledMetric(relativeTo: .body) private var minimumTextWidth: CGFloat = 108

    var body: some View {
        let hasAction = state == .unregistered || (state == .ready && inactiveReason == nil)
        Group {
            if hasAction {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        // Fit a common icon and text column. The name and route can wrap
                        // without changing the button placement from one Mac to the next.
                        actionRow(iconSize: 44, gap: 12, textWidth: preferredTextWidth)
                        actionRow(iconSize: 36, gap: 8, textWidth: minimumTextWidth)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        details(showsChevron: false)
                        actionLabel.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } else {
                details(showsChevron: inactiveReason == nil)
            }
        }
        .padding(.leading, 16).padding(.trailing, hasAction && state == .ready ? 6 : 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func actionRow(iconSize: CGFloat, gap: CGFloat, textWidth: CGFloat) -> some View {
        HStack(spacing: 8) {
            details(showsChevron: false, iconSize: iconSize, gap: gap)
                .frame(idealWidth: iconSize + gap + textWidth, maxWidth: .infinity, alignment: .leading)
            actionLabel
        }
    }

    private var actionLabel: some View {
        Text(state == .ready ? "connection.connect" : "pairing.action")
            .font(.subheadline.bold())
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
            .foregroundStyle(JIKAStyle.primaryButtonInk)
            .padding(.horizontal, 12).frame(minHeight: 32)
            .background(JIKAStyle.primaryButtonFill, in: Capsule())
            .overlay { Capsule().strokeBorder(JIKAStyle.accentLine).allowsHitTesting(false) }
    }

    private func details(showsChevron: Bool, iconSize: CGFloat = 44, gap: CGFloat = 12) -> some View {
        HStack(spacing: gap) {
            ConnectionGlyph(systemName: symbol ?? phoneMacSymbol(for: name), connected: state == .connected, size: iconSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(JIKAStyle.ink)
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                        .background {
                            if state == .connected { Circle().fill(JIKAStyle.accentSoft).padding(-3) }
                        }
                    Group {
                        if state == .ready, let source {
                            ViewThatFits(in: .horizontal) {
                                Text(verbatim: status + " · " + source).fixedSize()
                                Text(verbatim: status + "\n" + source)
                            }
                        } else {
                            Text(verbatim: [status, source].compactMap { $0 }.joined(separator: " · "))
                        }
                    }
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(JIKAStyle.muted)
                    if let transport {
                        Text(verbatim: "·").font(.footnote).foregroundStyle(JIKAStyle.muted)
                        ConnectionLatencyLabel(transport: transport)
                            .foregroundStyle(JIKAStyle.muted)
                            .fixedSize()
                            .id(ObjectIdentifier(transport))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(JIKAStyle.muted)
                    .accessibilityHidden(true)
            }
        }
    }
    var status: String {
        switch state {
        case .connected: L("connection.state.connected")
        case .ready: inactiveReason ?? L("connection.state.disconnected")
        case .working: L("connection.state.connecting")
        case .unregistered: L("connection.state.unregistered")
        }
    }
    private var statusColor: Color {
        switch state {
        case .connected: JIKAStyle.accent
        case .working: JIKAStyle.warning
        case .ready, .unregistered: JIKAStyle.tertiary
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
                PhoneDeviceRow(name: guest.name, state: .connected, source: L(.guestNamed(guest.method.sourceTitle)),
                               symbol: guest.method.symbol)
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
                        .labelStyle(PhoneQuickToolStyle(title: "terminal.title"))
                }
                if screenAvailable {
                    Button("screen.sharing.title", systemImage: "display") { open(.screen) }
                        .labelStyle(PhoneQuickToolStyle(title: "screen.sharing.title"))
                        .accessibilityIdentifier(screenID)
                }
                if files.access != .off {
                    Button("files.transfer.title", systemImage: "folder") { showingFiles = true }
                        .labelStyle(PhoneQuickToolStyle(title: "files.transfer.title"))
                        .accessibilityIdentifier("peer.files.open")
                }
                if browser.allowed {
                    Button("browser.title", systemImage: "globe") { showingBrowser = true }
                        .labelStyle(PhoneQuickToolStyle(title: "browser.title"))
                        .accessibilityIdentifier("peer.browser.open")
                }
            }
            .fullScreenCover(isPresented: $showingFiles) { RemoteFileBrowser(model: model) }
            .fullScreenCover(isPresented: $showingBrowser) {
                RemoteBrowserView(session: browser)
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
        .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
        .overlay { RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius).strokeBorder(JIKAStyle.accentLine).allowsHitTesting(false) }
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
        font(.title2.bold())
            .foregroundStyle(JIKAStyle.ink)
            .accessibilityAddTraits(.isHeader)
    }
}
