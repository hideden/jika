import SwiftUI

@MainActor
struct MacOutgoingDeviceList: View {
    @ObservedObject var connections: MacConnections
    let open: (MacDestination) -> Void
    let addMac: () -> Void
    var openConnectionSettings: (() -> Void)? = nil

    private struct Device: Identifiable {
        let id: MacDestination
        let name: String
        let symbol: String
        let state: OutgoingDeviceState
        let accessibilityID: String
    }

    private var devices: [Device] {
        let registered = connections.registered
        let macs = registered.visibleTargets.map { target in
            Device(id: .device(target.id), name: target.name, symbol: "laptopcomputer",
                   state: registered.listState(for: target.id, registered: target.registered), accessibilityID: "mac.connect.device")
        }
        let guests = connections.guests.sessions.filter { $0.phase == .connected }.map { guest in
            Device(id: .guest(guest.id), name: guest.name, symbol: guest.method.symbol,
                   state: .connected, accessibilityID: guest.method.connectedID)
        }
        return (macs + guests).sorted { $0.state.rawValue < $1.state.rawValue }
    }

    var body: some View {
        let setup = connections.registered.setup
        let devices = devices
        // The list of this Apple Account's Macs comes from iCloud, so there is nothing to refresh without it.
        let refreshBlocked = setup.isConnectionRouteEnabled(.icloud) ? nil : L("device.refresh.blocked.icloud.off")
        let addBlocked = MacRegistrationBlocker(setup)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 12) {
                    Text("connection.connect.other.mac")
                        .font(.title2.bold())
                        .foregroundStyle(JIKAStyle.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Button {
                        connections.registered.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(refreshBlocked != nil)
                    .help(refreshBlocked ?? L("device.refresh"))
                    .accessibilityLabel("device.refresh")
                    .accessibilityIdentifier("pair.personal.refresh")
                    Button(action: addMac) { Label("pairing.add.mac", systemImage: "plus") }
                        .disabled(addBlocked != nil)
                        .accessibilityIdentifier("mac.connect.device.add")
                }
                .buttonStyle(MacDashboardToolbarButton())
                if let addBlocked {
                    MacDisabledReason(message: addBlocked.message,
                                      openSettings: addBlocked.opensSettings ? openConnectionSettings : nil)
                        .accessibilityIdentifier("mac.connect.device.add.blocked")
                }
                if let refreshBlocked {
                    MacDisabledReason(message: refreshBlocked, openSettings: openConnectionSettings)
                        .accessibilityIdentifier("pair.personal.refresh.blocked")
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    deviceList(devices)
                    if ConnectionRoute.guest.isEnabled(in: setup.cloudPreferences) {
                        Button { open(.connectGuest) } label: {
                            Label("guest.connect.action", systemImage: "person")
                        }
                        .buttonStyle(MacDashboardToolbarButton())
                    }
                }
                .padding(1)
            }
        }
        .frame(maxWidth: 740)
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(JIKAStyle.canvas)
    }

    private func deviceList(_ devices: [Device]) -> some View {
        LazyVStack(spacing: 0) {
            if devices.isEmpty {
                Label("connection.mac.list.empty", systemImage: "laptopcomputer")
                    .font(.callout)
                    .foregroundStyle(JIKAStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 88)
            } else {
                ForEach(devices) { device in
                    if device.id != devices.first?.id { Divider().padding(.leading, 62) }
                    MacOutgoingDeviceRow(name: device.name, symbol: device.symbol, state: device.state) {
                        open(device.id)
                    }
                    .accessibilityIdentifier(device.accessibilityID)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
        .dashboardSurface()
    }
}

private struct MacOutgoingDeviceRow: View {
    let name: String
    let symbol: String
    let state: OutgoingDeviceState
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let status = state.listStatus
        Button(action: open) {
            HStack(spacing: 12) {
                ConnectionGlyph(systemName: symbol, connected: state == .connected, size: 36)
                Text(verbatim: name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(JIKAStyle.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(status.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(status.foreground)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(status.background, in: Capsule())
                    .fixedSize()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(JIKAStyle.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
            .background(hovered ? JIKAStyle.accentSoft : .clear)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(name)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(status.title))
    }
}

private extension OutgoingConnections {
    func listState(for id: String, registered: Bool = true) -> OutgoingDeviceState {
        let model = link(for: id)?.model
        let state = OutgoingDeviceState(model: model, registered: registered)
        let starting = isStartingConnection(to: id) || model?.pushBusy == true
        return state == .ready && starting ? .working : state
    }
}

private extension OutgoingDeviceState {
    var listStatus: (title: LocalizedStringKey, foreground: Color, background: Color) {
        switch self {
        case .connected: ("connection.state.connected", JIKAStyle.accentText, JIKAStyle.accentSoft)
        case .working: ("connection.state.connecting", JIKAStyle.warning, JIKAStyle.warning.opacity(0.12))
        case .ready: ("connection.state.disconnected", JIKAStyle.muted, JIKAStyle.raised)
        case .unregistered: ("connection.state.unregistered", JIKAStyle.muted, JIKAStyle.raised)
        }
    }
}

@MainActor
struct MacPairedDeviceList: View {
    private let actionWidth: CGFloat = 104
    @ObservedObject var connections: OutgoingConnections
    @ObservedObject var settings = MCPSettings.shared
    let open: (String) -> Void
    @State private var search = ""

    var body: some View {
        let peers = MCPPeer.pairedMacs(in: connections)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = peers.filter { query.isEmpty || $0.name.localizedStandardContains(query) || $0.id.localizedStandardContains(query) }
        GeometryReader { area in
            let inline = area.size.width >= 490
            VStack(alignment: .leading, spacing: 0) {
                MacDeviceListHeader(title: "pairing.paired", total: peers.count, matching: matches.count, width: area.size.width,
                                    searchID: "paired.device.search", search: $search)
                VStack(alignment: .leading, spacing: 12) {
                    MacDeviceTable {
                        HStack(spacing: 12) {
                            Text("device.title").frame(maxWidth: .infinity, alignment: .leading)
                            if inline {
                                Text("mcp.list.expose").frame(width: 115)
                                Text("connection.connect").frame(width: actionWidth)
                            }
                        }
                    } rows: {
                        if matches.isEmpty {
                            Text(query.isEmpty ? L("pairing.no.paired.macs") : L("device.search.no.matches"))
                                .foregroundStyle(JIKAStyle.muted).padding(.vertical, 12)
                        }
                        ForEach(matches) { peer in
                            if peer.id != matches.first?.id { Divider() }
                            row(peer, inline: inline)
                        }
                    }
                    if !peers.isEmpty && !settings.config.enabled {
                        Text("mcp.device.globaloff").font(.callout).foregroundStyle(JIKAStyle.muted)
                    }
                }
                .padding(.horizontal, area.size.width >= 560 ? 26 : 16).padding(.vertical, 24)
            }
        }
        .background(JIKAStyle.canvas)
    }

    private func row(_ peer: MCPPeer, inline: Bool) -> some View {
        let state = connections.listState(for: peer.id)
        let layout = inline ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        return layout {
            Button { open(peer.id) } label: {
                HStack(spacing: 10) {
                    ConnectionGlyph(systemName: "laptopcomputer", connected: state == .connected, size: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(verbatim: peer.name).font(.headline).lineLimit(2).truncationMode(.middle)
                            Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(JIKAStyle.muted)
                        }
                        HStack(spacing: 4) {
                            Circle().fill(state.listStatus.foreground).frame(width: 5, height: 5)
                            Text(state.listStatus.title).font(.caption).foregroundStyle(JIKAStyle.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: peer.name))
            .accessibilityValue(Text(state.listStatus.title))
            HStack(spacing: 12) {
                let toggle = Toggle("mcp.list.expose", isOn: settings.exposureBinding(for: peer.registration))
                    .toggleStyle(.switch).controlSize(.small)
                if inline {
                    toggle.labelsHidden().frame(width: 115)
                } else {
                    toggle.font(.callout)
                    Spacer(minLength: 0)
                }
                Group {
                    if state == .connected || state == .working {
                        Button("action.open") { open(peer.id) }.buttonStyle(MacDashboardToolbarButton())
                    } else {
                        Button {
                            connections.connect(to: peer.id)
                            open(peer.id)
                        } label: {
                            Label("connection.connect", systemImage: "link")
                                .lineLimit(1)
                        }
                        .buttonStyle(JIKAPrimaryButtonStyle(toolbar: true))
                        .disabled(!connections.canConnect(to: peer.id))
                        .accessibilityIdentifier("paired.device.connect")
                    }
                }
                .frame(width: inline ? actionWidth : nil)
            }
        }
        .padding(.vertical, 11)
    }
}
