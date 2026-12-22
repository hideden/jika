import SwiftUI
import UserNotifications

@MainActor
struct MacReceiveTab: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var connections: MacConnections
    @ObservedObject var guests: MacGuestReception
    var focusedID: String? = nil
    var openDevice: ((String) -> Void)? = nil
    var addDevice: ((KeyRegistrationMethod) -> Void)? = nil
    var openConnectionSettings: (() -> Void)? = nil
    @Binding var expanded: String?
    @State private var detail: IncomingDetail?
    @State private var removing: MacConnections.PermissionDevice?
    @State private var renaming: TerminalPerson?
    @State private var name = ""

    @State private var search = ""
    @State private var alertsDisabled = false

    private func refreshAlertSetting() async {
        guard MacConnectionNotice.enabled else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        alertsDisabled = settings.authorizationStatus == .denied ||
            (settings.authorizationStatus == .authorized && settings.alertSetting == .disabled)
    }

    private struct Columns {
        let bodyPadding: CGFloat
        let service: CGFloat
        let serviceCount: Int
        let inline: Bool
        static let rowInset: CGFloat = 16
        static let more: CGFloat = 26

        init(contentWidth: CGFloat) {
            bodyPadding = contentWidth >= 560 ? 26 : 16
            let rowWidth = contentWidth - 2 * (bodyPadding + Self.rowInset)
            let minimumColumn = MacServicePicker.width + 8
            let identityAndMenu = 130 + Self.more
            inline = rowWidth >= identityAndMenu + 4 * minimumColumn
            serviceCount = rowWidth >= 4 * minimumColumn ? 4 : rowWidth >= 2 * minimumColumn ? 2 : 1
            let available = inline ? rowWidth - identityAndMenu : rowWidth
            service = min(196, max(MacServicePicker.width, available / CGFloat(serviceCount)))
        }
    }

    private struct IncomingDetail: Identifiable {
        let model: SessionModel
        let name: String
        var id: ObjectIdentifier { ObjectIdentifier(model) }
    }

    var body: some View {
        let people = model.deviceListPeople
        let devices = connections.permissionDevices
        let guestIDs = guests.connected.map(\.rowID)
        VStack(alignment: .leading, spacing: 10) {
            if alertsDisabled && ConnectionRoute.apns.isEnabled(in: model.cloudPreferences) {
                notificationsOffBanner.padding(.horizontal, 16).padding(.top, 12)
            }
            GeometryReader { geometry in
                if let focusedID {
                    if let row = devices.first(where: { $0.id == focusedID }) {
                        deviceDetail(row)
                    } else if let entry = guests.connected.first(where: { $0.rowID == focusedID }) {
                        guestDetail(entry)
                    }
                } else if devices.isEmpty && guests.connected.isEmpty {
                    ScrollView { firstStep.frame(maxWidth: .infinity, minHeight: geometry.size.height) }
                } else {
                    deviceList(devices, people: people, width: geometry.size.width)
                }
            }
            if let reason = model.identityError {
                HStack {
                    Text(reason).font(.callout).foregroundStyle(JIKAStyle.danger)
                    Button("pairing.device.keys.reload") { model.loadIdentity() }
                }
            } else if let reason = model.error {
                Text(reason).font(.callout).foregroundStyle(JIKAStyle.danger)
            }
            if let reason = model.cloudListenerIssue {
                Text(reason).font(.callout).foregroundStyle(JIKAStyle.muted)
            }
        }
        .task { await refreshAlertSetting() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshAlertSetting() }
        }
        .background(JIKAStyle.canvas)
        .onChange(of: devices.map(\.id) + guestIDs, initial: true) { _, visibleIDs in
            if let expanded, !visibleIDs.contains(expanded) { self.expanded = nil }
            if expanded == nil, devices.count == 1 { expanded = devices.first?.id }
        }
        .sheet(item: $detail) { ConnectionDetailsView(model: $0.model, peerName: $0.name) }
        .confirmationDialog(
            L(.pairingUnpairNamedPrompt(removing?.name ?? "")),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { device in
            Button("pairing.unpair", role: .destructive) {
                Task {
                    await model.unregisterDevice(device.id)
                    await connections.registered.disconnect(device.id)
                }
            }
            Button("action.cancel", role: .cancel) {}
        } message: { device in
            Text(.pairingUnpairFingerprintWarning(String(device.id.prefix(8))))
        }
        .sheet(item: $renaming) { person in
            VStack(alignment: .leading, spacing: 14) {
                Text("person.connection.name").font(.headline)
                TextField("field.name", text: $name)
                HStack {
                    Spacer()
                    Button("action.cancel") { renaming = nil }.keyboardShortcut(.cancelAction)
                    Button("action.save") { model.renameTerminalPerson(person.id, to: name); renaming = nil }
                        .disabled(TerminalPerson.normalizedName(name) == nil)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(minWidth: 300)
        }
    }

    /// Requests arrive as notifications, so say what is missed while they are off.
    private var notificationsOffBanner: some View {
        let icon = Image(systemName: "bell.slash.fill").font(.system(size: 15))
            .foregroundStyle(JIKAStyle.warning).accessibilityHidden(true)
        let message = VStack(alignment: .leading, spacing: 2) {
            Text("notifications.off.title").font(.system(size: 13, weight: .semibold)).foregroundStyle(JIKAStyle.ink)
            Text("notifications.off.detail").font(.system(size: 12)).foregroundStyle(JIKAStyle.muted)
        }
        let settings = Button("settings.system.open") { NSWorkspace.shared.open(MacConnectionNotice.systemSettingsURL) }
            .buttonStyle(MacDashboardToolbarButton()).fixedSize()
            .accessibilityIdentifier("receive.notifications.settings")
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.cardRadius)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                icon
                message
                Spacer(minLength: 8)
                settings
            }
            HStack(alignment: .top, spacing: 12) {
                icon.padding(.top, 1)
                VStack(alignment: .leading, spacing: 8) {
                    message.fixedSize(horizontal: false, vertical: true)
                    settings
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(JIKAStyle.warning.opacity(0.12), in: shape)
        .overlay { shape.strokeBorder(JIKAStyle.warning.opacity(0.35)).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("receive.notifications.off")
    }

    /// Shown instead of an empty table: adding a device is the only useful thing to do here.
    private var firstStep: some View {
        let blocker = MacRegistrationBlocker(model)
        return VStack(spacing: 0) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 42, weight: .light)).foregroundStyle(JIKAStyle.accentText)
                .frame(height: 56).accessibilityHidden(true)
            Text("permissions.empty.title")
                .font(.system(size: 17, weight: .bold)).foregroundStyle(JIKAStyle.ink)
                .padding(.top, 8).accessibilityAddTraits(.isHeader)
            Text("permissions.empty.detail")
                .font(.system(size: 13)).foregroundStyle(JIKAStyle.muted)
                .padding(.top, 4)
            if let addDevice {
                let showQR = Button { addDevice(.qr) } label: { Label("permissions.empty.add.qr", systemImage: "qrcode") }
                    .buttonStyle(JIKAPrimaryButtonStyle(toolbar: true)).fixedSize()
                    .accessibilityIdentifier("receive.empty.add.qr")
                let issueCode = Button { addDevice(.code) } label: { Label("invitation.code.issue", systemImage: "ticket") }
                    .buttonStyle(MacDashboardToolbarButton()).fixedSize()
                    .accessibilityIdentifier("receive.empty.add.code")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { showQR; issueCode }
                    VStack(spacing: 8) { showQR; issueCode }
                }
                .disabled(blocker != nil)
                .padding(.top, 16)
                if let blocker {
                    MacDisabledReason(message: blocker.message, centered: true,
                                      openSettings: blocker.opensSettings ? openConnectionSettings : nil)
                        .padding(.top, 10)
                }
            }
            if ConnectionRoute.icloud.isEnabled(in: model.cloudPreferences) {
                Label("permissions.empty.account.hint", systemImage: "icloud")
                    .font(.system(size: 11.5)).foregroundStyle(JIKAStyle.muted)
                    .padding(.top, 16)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 420)
        .padding(24)
        .accessibilityIdentifier("receive.empty")
    }

    private func deviceList(_ devices: [MacConnections.PermissionDevice], people: [TerminalPerson], width: CGFloat) -> some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = devices.filter { $0.matches(query) }
        let total = devices.count + guests.connected.count
        let matching = matches.count + guests.connected.filter { query.isEmpty || $0.name.localizedStandardContains(query) }.count
        let columns = Columns(contentWidth: width)
        return VStack(alignment: .leading, spacing: 0) {
            MacDeviceListHeader(title: "permissions.title", total: total, matching: matching, width: width,
                                searchID: "receive.device.search", search: $search)
            MacDeviceTable {
                HStack(spacing: 0) {
                    Text("device.title").frame(maxWidth: .infinity, alignment: .leading)
                    if columns.inline {
                        Text("terminal.title").frame(width: columns.service, alignment: .leading)
                        Text("screen.sharing.title").frame(width: columns.service, alignment: .leading)
                        Text("files.sharing.title").frame(width: columns.service, alignment: .leading)
                        Text("browser.title").frame(width: columns.service, alignment: .leading)
                        Color.clear.frame(width: Columns.more, height: 1)
                    }
                }
            } rows: {
                activeGuestRows(query)
                ForEach(matches) { row in
                    deviceRow(row, people: people, hasNamesake: devices.contains { $0.id != row.id && $0.name == row.name },
                              columns: columns)
                    if row.id != matches.last?.id { Divider() }
                }
                if matching == 0 {
                    Text(query.isEmpty ? L("device.list.empty") : L("device.search.no.matches"))
                        .foregroundStyle(JIKAStyle.muted)
                        .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, columns.bodyPadding).padding(.top, 24).padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func activeGuestRows(_ query: String) -> some View {
        let incoming = guests.connected.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        if !incoming.isEmpty {
            Text("guest.connected.devices").font(.subheadline.weight(.semibold)).foregroundStyle(JIKAStyle.muted)
            ForEach(incoming) { entry in guestRow(entry) }
            Divider()
        }
    }

    private func incomingSession(for fingerprint: String) -> SessionModel? {
        model.incomingRegisteredSession(for: fingerprint) ??
            (model.registeredScreenPeer == fingerprint ? model : nil)
    }

    private func deviceDetail(_ row: MacConnections.PermissionDevice) -> some View {
        let incoming = incomingSession(for: row.id)
        let session = incoming?.registeredScreenPeer == row.id ? incoming : nil
        return MacPeerDetailPage(name: row.name, symbol: row.symbol,
                                 status: session == nil ? "connection.state.disconnected" : "connection.active",
                                 transport: session?.transport, relayed: session?.usingTURN == true, contentWidth: 632) {
            if let session {
                HStack(spacing: 8) {
                    ConnectionDetailsButton(title: L("connection.details.title")) {
                        ConnectionDetailsView(model: session, peerName: row.name)
                    }
                    Button("connection.disconnect", role: .destructive) {
                        Task { await model.disconnectRegisteredDevice(row.id) }
                    }
                }
                .buttonStyle(MacDashboardToolbarButton())
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                let title = Text("permissions.title")
                    .font(.headline)
                    .foregroundStyle(JIKAStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                let notifications = MacTerminalDeviceToggle(model: model, session: session ?? model, peer: row.id)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        title
                        Spacer(minLength: 12)
                        notifications
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        title
                        notifications
                    }
                }
                MacReceiverServices(model: model, fingerprint: row.id, layout: .detail)
            }
            if let session {
                ConnectionStatusSections(model: session, peerName: row.name, showsDetailsLink: false)
                    .id(ObjectIdentifier(session.transport))
            }
            PeerConnectionRoutes(connections: connections.registered, fingerprint: row.id, incoming: true)
            Fingerprint(label: L("pairing.fingerprint.title"), value: row.id)
            Button("pairing.unpair", role: .destructive) { removing = row }
                .buttonStyle(MacDashboardToolbarButton())
                .accessibilityIdentifier("receive.device.unregister")
        }
    }

    private func guestDetail(_ entry: MacGuestReception.Entry) -> some View {
        MacPeerDetailPage(name: entry.name, symbol: "person", status: "connection.active", transport: entry.model.transport) {
            HStack(spacing: 8) {
                ConnectionDetailsButton(title: L("connection.details.title")) {
                    ConnectionDetailsView(guest: entry.model, peerName: entry.name)
                }
                Button("connection.disconnect", role: .destructive) { guests.remove(entry) }
            }
            .buttonStyle(MacDashboardToolbarButton())
        } content: {
            MacGuestServices(guest: entry.model).padding(16).dashboardSurface()
            ConnectionStatusSections(guest: entry.model, peerName: entry.name, showsDetailsLink: false)
        }
    }

    private func deviceRow(_ row: MacConnections.PermissionDevice, people: [TerminalPerson], hasNamesake: Bool, columns: Columns) -> some View {
        let device = row.device
        let person = row.person
        let displayName = row.name
        let incomingSession = self.incomingSession(for: device.id)
        let incoming = incomingSession?.registeredScreenPeer == device.id
        let outgoingModel = connections.registered.link(for: device.id)?.model
        let outgoing = outgoingModel?.phase == .connected
        let fingerprint = String(device.id.prefix(8))
        let fallbackName = L(.deviceGeneratedName(fingerprint))
        let subtitle: String?
        if person.name != displayName && person.name != fallbackName {
            subtitle = displayName == fallbackName ? person.name : "\(person.name) · \(fingerprint)"
        } else if displayName != fallbackName && hasNamesake {
            subtitle = fingerprint
        } else {
            subtitle = nil
        }
        let icon = row.symbol
        let reception = incomingSession ?? model
        let incomingStage: ConnectionProgress.Stage? = if incomingSession?.usesLocalSignaling == true || incomingSession?.usesServerSignaling == true {
            switch incomingSession?.phase {
            case .preparingAnswer: .gathering
            case .connecting: .connecting
            default: nil
            }
        } else { nil }
        let pushIssue = !incoming && reception.usesPushSignaling && reception.error != nil &&
            reception.incomingPushExchange?.peerFingerprint == device.id
            ? reception.incomingPushExchange?.answer.failureMessage : nil
        let issue = reception.incomingProtocolIssue?.peer == device.id ? reception.incomingProtocolIssue?.message : pushIssue
        let identityLabel = HStack(spacing: 10) {
            ConnectionGlyph(systemName: icon, connected: incoming || outgoing, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: displayName).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    .truncationMode(.middle).foregroundStyle(JIKAStyle.ink)
                HStack(spacing: 5) {
                    Circle().fill(issue != nil ? JIKAStyle.danger : incoming || outgoing ? JIKAStyle.accent : JIKAStyle.muted.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(issue != nil ? L("connection.failed.status") : incoming && outgoing ? L("connection.bidirectional") :
                            incoming ? L("connection.incoming.mac.title") : outgoing ? L("connection.outgoing.mac.title") :
                            incomingStage != nil ? L("connection.state.connecting") : L("connection.state.disconnected"))
                }
                .font(.system(size: 11)).foregroundStyle(JIKAStyle.muted)
                if let subtitle { Text(verbatim: subtitle).font(.caption2).foregroundStyle(JIKAStyle.muted) }
            }
        }
        .accessibilityElement(children: .combine)
        let identity = Group {
            if let openDevice {
                Button { openDevice(device.id) } label: { identityLabel.contentShape(Rectangle()) }.buttonStyle(.plain)
            } else { identityLabel }
        }
        .accessibilityIdentifier("receive.device.row")

        let notifications = MacTerminalDeviceToggle(model: model, session: incomingSession ?? model, peer: device.id)
        let controls = MacReceiverServices(model: model, fingerprint: device.id, columnWidth: columns.service,
                                           columnCount: columns.serviceCount, showsColumnLabels: !columns.inline)
        let menu = Menu {
            Button("person.rename") { name = person.name; renaming = person }
            if people.count > 1 {
                Menu("person.assign.device") {
                    ForEach(people.filter { $0.id != person.id }) { destination in
                        Button(destination.name) { model.moveTerminalDevice(device.id, to: destination.id) }
                    }
                }
            }
            if person.devices.count > 1 {
                Button("person.move.separate") { model.moveTerminalDevice(device.id, to: nil) }
            }
            if let incomingSession, incoming {
                Button(outgoing ? L("connection.details.incoming") : L("connection.info")) {
                    detail = IncomingDetail(model: incomingSession, name: displayName)
                }
            }
            if let outgoingModel, outgoing {
                Button(incoming ? L("connection.details.outgoing") : L("connection.info")) {
                    detail = IncomingDetail(model: outgoingModel, name: displayName)
                }
            }
            Divider()
            if incoming || outgoing {
                Button("connection.force.disconnect", role: .destructive) {
                    Task {
                        if incoming { await model.disconnectRegisteredDevice(device.id) }
                        if outgoing { await connections.registered.disconnect(device.id) }
                    }
                }
                .accessibilityIdentifier("receive.device.disconnect")
            }
            Button("pairing.unpair", role: .destructive) { removing = row }
                .accessibilityIdentifier("receive.device.unregister")
        } label: { Image(systemName: "ellipsis").frame(width: Columns.more, height: 24) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(L(.deviceManageNamed(displayName)))
        .tint(JIKAStyle.muted)
        return VStack(alignment: .leading, spacing: 4) {
            if columns.inline {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        identity
                        notifications
                    }
                    .padding(.trailing, 8).frame(maxWidth: .infinity, alignment: .leading)
                    controls
                    menu.frame(width: Columns.more)
                }
            } else {
                HStack { identity; Spacer(minLength: 0); menu }
                notifications
                controls
            }
            if let incomingStage, let route = incomingSession?.localDirectRoute {
                ConnectionProgressDiagram(progress: .init(method: .local(route), usesSTUN: false, stage: incomingStage),
                                          peerName: displayName, peerSymbol: route == .hotspot ? "iphone" : icon)
            } else if let incomingStage, let incomingSession, incomingSession.usesServerSignaling {
                ConnectionProgressDiagram(progress: .init(method: .signaling, usesSTUN: incomingSession.useSTUN, stage: incomingStage),
                                          peerName: displayName, peerSymbol: icon)
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(JIKAStyle.danger) }
            if incoming, let issue = incomingSession?.registeredScreenError {
                Text(issue).font(.caption).foregroundStyle(JIKAStyle.danger)
            } else if incoming, device.screenDisplayUUID != nil, incomingSession?.registeredScreenDisplayID == nil {
                Text("screen.display.waiting").font(.caption).foregroundStyle(JIKAStyle.muted)
            }
        }
        .padding(.vertical, columns.inline ? 6 : 10)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
    }

    private func guestRow(_ entry: MacGuestReception.Entry) -> some View {
        ReceiveDeviceRow(id: entry.rowID, name: entry.name, subtitle: L(.guestNamed(entry.method.sourceTitle)),
                         icon: entry.method.symbol, open: openDevice, expanded: $expanded) {
            MacGuestServices(guest: entry.model)
            ConnectionDetailsButton { ConnectionDetailsView(guest: entry.model, peerName: entry.name) }
            Divider()
            Button("connection.force.disconnect", systemImage: "bolt.slash", role: .destructive) { guests.remove(entry) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("receive.guest.disconnect")
        }
    }
}

private extension IncomingPushExchange.Answer {
    var failureMessage: String? {
        switch self {
        case let .preparationFailed(_, message), let .failed(_, _, message): message
        default: nil
        }
    }
}

@MainActor
struct ReceiveDeviceRow<Controls: View>: View {
    let id: String
    let name: String
    let subtitle: String?
    let icon: String
    let open: ((String) -> Void)?
    @Binding var expanded: String?
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        let isExpanded = Binding(get: { expanded == id }, set: { expanded = $0 ? id : nil })
        DisclosureGroup(isExpanded: isExpanded) {
            VStack(alignment: .leading, spacing: 14, content: controls)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(JIKAStyle.canvas, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
                .padding(.top, 4)
                .padding(.bottom, 4)
        } label: {
            HStack(spacing: 10) {
                ConnectionGlyph(systemName: icon, tint: JIKAStyle.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Group {
                        if let open {
                            Button { open(id) } label: { Text(verbatim: name) }.buttonStyle(.plain)
                        } else { Text(verbatim: name) }
                    }
                    .font(.headline).foregroundStyle(JIKAStyle.ink).lineLimit(2).truncationMode(.middle)
                    if let subtitle { Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 6)
                Label("connection.incoming.mac.badge", systemImage: "arrow.down.left")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .foregroundStyle(JIKAStyle.accentText)
                    .background(JIKAStyle.accentSoft, in: Capsule()).fixedSize()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            // The name can be a separate navigation button. Keep it out of a second button.
            .onTapGesture { isExpanded.wrappedValue.toggle() }
            .accessibilityIdentifier("receive.device.row")
        }
    }
}

