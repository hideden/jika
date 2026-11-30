import SwiftUI
import UserNotifications

@MainActor
struct MacReceiveTab: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var connections: MacConnections
    @ObservedObject var guests: MacGuestReception
    let openTerminal: (SessionModel, String) -> Void
    @State private var outgoingGuest: OutgoingGuest?
    @Binding var expanded: String?
    @State private var detail: IncomingDetail?
    @State private var removing: TerminalPerson.Device?
    @State private var renaming: TerminalPerson?
    @State private var name = ""

    @State private var search = ""
    @State private var rowsHeight: CGFloat?
    @State private var showingRegistration = false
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

    private struct ListedDevice: Identifiable {
        let device: TerminalPerson.Device
        let person: TerminalPerson
        let name: String
        var id: String { device.id }

        func matches(_ query: String) -> Bool {
            query.isEmpty || name.localizedStandardContains(query) ||
                person.name.localizedStandardContains(query) || id.localizedStandardContains(query)
        }
    }

    var body: some View {
        let people = model.deviceListPeople
        let devices = people.flatMap { person in
            person.devices.map { ListedDevice(device: $0, person: person, name: displayName(for: $0)) }
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        let guestIDs = guests.connected.map(\.rowID) + connectedOutgoingGuests.map { $0.id.uuidString }
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geometry in
                deviceList(devices, people: people, width: geometry.size.width)
            }
            if let reason = model.identityError {
                HStack {
                    Text(reason).font(.callout).foregroundStyle(JIKAStyle.danger)
                    Button("端末の鍵を読み込み直す") { model.loadIdentity() }
                }
            }
            if let reason = model.cloudListenerIssue {
                Text(reason).font(.callout).foregroundStyle(JIKAStyle.muted)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if alertsDisabled {
                Text("システム設定の「通知」で JIKA の通知を許可すると、端末登録や接続に関する通知を表示できます。")
                    .font(.caption).foregroundStyle(JIKAStyle.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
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
        .sheet(isPresented: $showingRegistration, onDismiss: model.cancelKeyRegistration) {
            MacDeviceRegistrationSheet(model: model)
        }
        .sheet(item: $detail) { ConnectionDetailsView(model: $0.model, peerName: $0.name) }
        .sheet(item: $outgoingGuest) { guest in
            MacGuestDetail(guest: guest, workspace: connections.terminalWorkspace, screenWindows: connections.screenWindows,
                           close: { outgoingGuest = nil }, openTerminal: openTerminal)
        }
        .confirmationDialog(
            L("「\(removing?.displayName ?? "")」の登録を解除しますか？"),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { device in
            Button("登録を解除", role: .destructive) {
                Task {
                    await model.unregisterDevice(device.id)
                    await connections.registered.disconnect(device.id)
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: { device in
            Text("指紋 \(device.id.prefix(8)) の端末を切断し、サービスの許可を解除します。次回の接続には再登録が必要です。")
        }
        .sheet(item: $renaming) { person in
            VStack(alignment: .leading, spacing: 14) {
                Text("相手の名前").font(.headline)
                TextField("名前", text: $name)
                HStack {
                    Spacer()
                    Button("キャンセル") { renaming = nil }.keyboardShortcut(.cancelAction)
                    Button("保存") { model.renameTerminalPerson(person.id, to: name); renaming = nil }
                        .disabled(TerminalPerson.normalizedName(name) == nil)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(minWidth: 300)
        }
    }

    private var connectedOutgoingGuests: [OutgoingGuest] {
        connections.guests.sessions.filter { $0.phase == .connected }
    }

    private func deviceList(_ devices: [ListedDevice], people: [TerminalPerson], width: CGFloat) -> some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = devices.filter { $0.matches(query) }
        let guestCount = guests.connected.count + connectedOutgoingGuests.count
        let total = devices.count + guestCount
        let matching = matches.count + guests.connected.filter { query.isEmpty || $0.name.localizedStandardContains(query) }.count
            + connectedOutgoingGuests.filter { query.isEmpty || $0.name.localizedStandardContains(query) }.count
        let columns = Columns(contentWidth: width)
        let showSearch = total > 0 || !search.isEmpty
        let inlineSearch = width >= 540
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("アクセス許可").font(.system(size: 15, weight: .semibold)).foregroundStyle(JIKAStyle.ink)
                    .fixedSize()
                Text(query.isEmpty ? L("\(total) 台") : L("\(matching) / \(total) 台"))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(JIKAStyle.muted)
                    .fixedSize()
                Spacer(minLength: 0)
                if showSearch && inlineSearch { searchField.frame(width: min(190, width * 0.30)) }
                Button {
                    showingRegistration = true
                } label: {
                    Label("デバイスを追加", systemImage: "plus")
                }
                .buttonStyle(JIKAPrimaryButtonStyle(toolbar: true))
                .help("登録用 QR を表示")
                .accessibilityLabel("デバイスを追加")
                .accessibilityIdentifier("receive.device.add")
            }
            .padding(.horizontal, 18).frame(height: 52)
            Divider()
            if showSearch && !inlineSearch {
                searchField.padding(.horizontal, columns.bodyPadding).padding(.top, 14)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    Text("デバイス").frame(maxWidth: .infinity, alignment: .leading)
                    if columns.inline {
                        Text("ターミナル").frame(width: columns.service, alignment: .leading)
                        Text("画面共有").frame(width: columns.service, alignment: .leading)
                        Text("ファイル共有").frame(width: columns.service, alignment: .leading)
                        Text("ブラウザ").frame(width: columns.service, alignment: .leading)
                        Color.clear.frame(width: Columns.more, height: 1)
                    }
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(JIKAStyle.muted)
                .padding(.horizontal, Columns.rowInset).frame(height: 34)
                .background(JIKAStyle.raised, in: UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12))
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        activeGuestRows(query)
                        ForEach(matches) { row in
                            deviceRow(row, people: people, hasNamesake: devices.contains { $0.id != row.id && $0.name == row.name },
                                      columns: columns)
                            if row.id != matches.last?.id { Divider() }
                        }
                        if matching == 0 {
                            Text(query.isEmpty ? L("追加済みのデバイスはありません") : L("一致するデバイスはありません"))
                                .foregroundStyle(JIKAStyle.muted)
                                .padding(.vertical, 10)
                        }
                    }
                    .padding(.horizontal, Columns.rowInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { rowsHeight = $0 }
                }
                .frame(maxHeight: rowsHeight)
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12))
            }
            .dashboardSurface()
            .padding(.horizontal, columns.bodyPadding).padding(.top, 24).padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("デバイスを検索", text: $search)
                .textFieldStyle(.plain).foregroundStyle(JIKAStyle.ink)
                .accessibilityIdentifier("receive.device.search")
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("検索をクリア")
            }
        }
        .font(.system(size: 13)).foregroundStyle(JIKAStyle.muted)
        .padding(.horizontal, 8).frame(height: 28)
        .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(JIKAStyle.separator).allowsHitTesting(false) }
    }

    @ViewBuilder private func activeGuestRows(_ query: String) -> some View {
        let incoming = guests.connected.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        let outgoing = connectedOutgoingGuests.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        if !incoming.isEmpty || !outgoing.isEmpty {
            Text("接続中のゲスト").font(.subheadline.weight(.semibold)).foregroundStyle(JIKAStyle.muted)
            ForEach(incoming) { entry in
                guestRow(id: entry.rowID, name: entry.name, method: entry.method, model: entry.model, invitation: entry.services) { guests.remove(entry) }
            }
            ForEach(outgoing) { guest in
                guestRow(id: guest.id.uuidString, name: guest.name, method: guest.method, model: guest.model,
                         showTools: { outgoingGuest = guest }) { guest.model.stop() }
            }
            Divider()
        }
    }

    private func displayName(for device: TerminalPerson.Device) -> String {
        if let session = incomingSession(for: device.id), session.registeredScreenPeer == device.id,
           let name = session.peerDisplayName { return name }
        if let outgoing = connections.registered.link(for: device.id)?.model,
           outgoing.phase == .connected, let name = outgoing.peerDisplayName { return name }
        return model.personalDevices.first { $0.id == device.id }?.name ?? device.displayName
    }

    private func incomingSession(for fingerprint: String) -> SessionModel? {
        model.incomingRegisteredSession(for: fingerprint) ??
            (model.registeredScreenPeer == fingerprint ? model : nil)
    }

    private func deviceRow(_ row: ListedDevice, people: [TerminalPerson], hasNamesake: Bool, columns: Columns) -> some View {
        let device = row.device
        let person = row.person
        let displayName = row.name
        let incomingSession = self.incomingSession(for: device.id)
        let incoming = incomingSession?.registeredScreenPeer == device.id
        let outgoingModel = connections.registered.link(for: device.id)?.model
        let outgoing = outgoingModel?.phase == .connected
        let known = model.personalDevices.first { $0.id == device.id }
        let fingerprint = String(device.id.prefix(8))
        let fallbackName = L("端末 \(fingerprint)")
        let subtitle: String?
        if person.name != displayName && person.name != fallbackName {
            subtitle = displayName == fallbackName ? person.name : "\(person.name) · \(fingerprint)"
        } else if displayName != fallbackName && hasNamesake {
            subtitle = fingerprint
        } else {
            subtitle = nil
        }
        let icon = known.map { $0.kind == .mac ? "laptopcomputer" : "iphone" } ?? "display.2"
        let reception = incomingSession ?? model
        let pushIssue = !incoming && reception.usesPushSignaling && reception.error != nil &&
            reception.incomingPushExchange?.peerFingerprint == device.id
            ? reception.incomingPushExchange?.answer.failureMessage : nil
        let issue = reception.incomingProtocolIssue?.peer == device.id ? reception.incomingProtocolIssue?.message : pushIssue
        let identity = HStack(spacing: 10) {
            ConnectionGlyph(systemName: icon, connected: incoming || outgoing, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: displayName).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    .truncationMode(.middle).foregroundStyle(JIKAStyle.ink)
                HStack(spacing: 5) {
                    Circle().fill(issue != nil ? JIKAStyle.danger : incoming || outgoing ? JIKAStyle.accent : JIKAStyle.muted.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(issue != nil ? L("接続に失敗") : incoming && outgoing ? L("双方向で接続中") :
                            incoming ? L("この Mac に接続中") : outgoing ? L("この Mac から接続中") : L("未接続"))
                }
                .font(.system(size: 11)).foregroundStyle(JIKAStyle.muted)
                if let subtitle { Text(verbatim: subtitle).font(.caption2).foregroundStyle(JIKAStyle.muted) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("receive.device.row")

        let controls = MacReceiverServices(model: model, fingerprint: device.id, columnWidth: columns.service,
                                           columnCount: columns.serviceCount, showsColumnLabels: !columns.inline)
        let menu = Menu {
            Button("相手の名前を変更") { name = person.name; renaming = person }
            if people.count > 1 {
                Menu("端末を割り当てる相手") {
                    ForEach(people.filter { $0.id != person.id }) { destination in
                        Button(destination.name) { model.moveTerminalDevice(device.id, to: destination.id) }
                    }
                }
            }
            if person.devices.count > 1 {
                Button("別の人として分ける") { model.moveTerminalDevice(device.id, to: nil) }
            }
            if let incomingSession, incoming {
                Button(outgoing ? L("接続情報（この Mac に接続）") : L("接続情報")) {
                    detail = IncomingDetail(model: incomingSession, name: displayName)
                }
            }
            if let outgoingModel, outgoing {
                Button(incoming ? L("接続情報（この Mac から接続）") : L("接続情報")) {
                    detail = IncomingDetail(model: outgoingModel, name: displayName)
                }
            }
            Divider()
            if incoming || outgoing {
                Button("強制切断", role: .destructive) {
                    Task {
                        if incoming { await model.disconnectRegisteredDevice(device.id) }
                        if outgoing { await connections.registered.disconnect(device.id) }
                    }
                }
                .accessibilityIdentifier("receive.device.disconnect")
            }
            Button("登録を解除", role: .destructive) { removing = device }
                .accessibilityIdentifier("receive.device.unregister")
        } label: { Image(systemName: "ellipsis").frame(width: Columns.more, height: 24) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("\(displayName)の管理")
        .tint(JIKAStyle.muted)
        return VStack(alignment: .leading, spacing: 4) {
            if columns.inline {
                HStack(alignment: .top, spacing: 0) {
                    identity.padding(.trailing, 8).frame(maxWidth: .infinity, alignment: .leading)
                    controls
                    menu.frame(width: Columns.more)
                }
            } else {
                HStack { identity; Spacer(minLength: 0); menu }
                controls
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(JIKAStyle.danger) }
            if incoming, let issue = incomingSession?.registeredScreenError {
                Text(issue).font(.caption).foregroundStyle(JIKAStyle.danger)
            } else if incoming, device.screenDisplayUUID != nil, incomingSession?.registeredScreenDisplayID == nil {
                Text("ディスプレイの復帰待ち").font(.caption).foregroundStyle(JIKAStyle.muted)
            }
        }
        .padding(.vertical, columns.inline ? 6 : 10)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
    }

    private func guestRow(id: String, name: String, method: GuestExchangeMethod, model: GuestConnectionModel,
                          invitation: MacGuestReception.InvitationServices? = nil,
                          showTools: (() -> Void)? = nil, disconnect: @escaping () -> Void) -> some View {
        ReceiveDeviceRow(id: id, name: name, subtitle: L("ゲスト · \(method.sourceTitle)"),
                         icon: method.symbol, incoming: model.isHost,
                         outgoing: !model.isHost, expanded: $expanded) {
            if model.isHost {
                MacGuestServices(guest: model, invitation: invitation)
            }
            if let showTools {
                Button("接続先を開く", systemImage: "laptopcomputer", action: showTools)
            }
            ConnectionDetailsButton { ConnectionDetailsView(guest: model, peerName: name) }
            Divider()
            Button("強制切断", systemImage: "bolt.slash", role: .destructive, action: disconnect)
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
private struct ReceiveDeviceRow<Controls: View>: View {
    let id: String
    let name: String
    let subtitle: String?
    let icon: String
    let incoming: Bool
    let outgoing: Bool
    var issue: String? = nil
    @Binding var expanded: String?
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded == id }, set: { expanded = $0 ? id : nil })) {
            VStack(alignment: .leading, spacing: 14, content: controls)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(JIKAStyle.canvas, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 4)
                .padding(.bottom, 4)
        } label: {
            HStack(spacing: 10) {
                ConnectionGlyph(systemName: icon, tint: incoming || outgoing ? JIKAStyle.accent : JIKAStyle.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name)
                        .font(.headline)
                        .foregroundStyle(JIKAStyle.ink)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if let subtitle { Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 6)
                if incoming || outgoing {
                    HStack(spacing: 5) {
                        Image(systemName: incoming && outgoing ? "arrow.left.arrow.right" : incoming ? "arrow.down.left" : "arrow.up.right")
                            .foregroundStyle(JIKAStyle.accent)
                            .accessibilityHidden(true)
                        Text(incoming && outgoing ? L("双方向で接続中") : incoming ? L("このMacに接続中") : L("このMacから接続中"))
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .foregroundStyle(JIKAStyle.accentText)
                    .background(JIKAStyle.accentSoft, in: Capsule())
                    .fixedSize()
                } else if issue != nil {
                    Text("接続に失敗").font(.caption).foregroundStyle(JIKAStyle.danger)
                } else {
                    Text("未接続").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .accessibilityIdentifier("receive.device.row")
        }
    }
}
