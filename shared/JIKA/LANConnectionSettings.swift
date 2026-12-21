import CoreLocation
import SwiftUI

@MainActor
private final class SSIDLocationAccess: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    enum Status { case notRequested, reduced, granted, denied }

    private let manager = CLLocationManager()
    @Published private(set) var status: Status = .notRequested

    override init() {
        super.init()
        manager.delegate = self
        refresh()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        refresh()
    }

    func refresh() {
        switch manager.authorizationStatus {
        case .notDetermined: status = .notRequested
        #if os(iOS)
        case .authorizedWhenInUse, .authorizedAlways:
            status = manager.accuracyAuthorization == .fullAccuracy ? .granted : .reduced
        #else
        case .authorizedAlways: status = .granted
        #endif
        default: status = .denied
        }
    }

    func requestAfterExplanation() {
        refresh()
        switch status {
        case .notRequested: manager.requestWhenInUseAuthorization()
        #if os(iOS)
        case .reduced:
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "WiFiNetworkName") { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        #endif
        default: break
        }
    }
}

/// Whether the network this device is on right now qualifies for a direct connection.
enum LANDirectStatus: Equatable {
    /// Qualifies through a listed Wi-Fi name.
    case wifi(String)
    /// Qualifies through a listed gateway.
    case network
    /// On a Wi-Fi network that is not on the list.
    case unlistedWiFi(String)
    case unavailable

    /// `allowed` is the monitor's verdict. The Wi-Fi names only decide which line describes it.
    init(allowed: Bool, currentSSIDs: [String], rules: LANConnectionRules) {
        func listed(_ ssid: String) -> Bool { rules.ssids.contains { $0.utf8.elementsEqual(ssid.utf8) } }
        if allowed {
            self = currentSSIDs.first(where: listed).map(Self.wifi) ?? .network
        } else if let ssid = currentSSIDs.first(where: { !listed($0) }) {
            self = .unlistedWiFi(ssid)
        } else {
            self = .unavailable
        }
    }

    var qualifies: Bool {
        switch self {
        case .wifi, .network: true
        case .unlistedWiFi, .unavailable: false
        }
    }

    var message: LocalizedStringResource {
        switch self {
        case .wifi(let name): .lanStatusMatchedWifi(name)
        case .network: "lan.status.matched.network"
        case .unlistedWiFi(let name): .lanStatusUnlistedWifi(name)
        case .unavailable: "lan.status.unmatched"
        }
    }
}

private enum ConnectionRouteText {
    #if os(macOS)
    static let icloud: LocalizedStringKey = "connection.route.icloud.mac.hint"
    static let push: LocalizedStringKey = "connection.route.push.mac.hint"
    static let guest: LocalizedStringKey = "connection.route.guest.mac.hint"
    static let hotspot: LocalizedStringKey = "connection.route.hotspot.mac.hint"
    static let lanTitle: LocalizedStringKey = "lan.direct.enabled"
    static let lan: LocalizedStringKey = "lan.direct.hint"
    #else
    static let icloud: LocalizedStringKey = "connection.route.icloud.ios.hint"
    static let push: LocalizedStringKey = "connection.route.push.ios.hint"
    static let guest: LocalizedStringKey = "connection.route.guest.ios.hint"
    @MainActor static var hotspot: LocalizedStringKey {
        UIDevice.current.userInterfaceIdiom == .pad
            ? "connection.route.hotspot.ipad.hint" : "connection.route.hotspot.iphone.hint"
    }
    // iOS matches Wi-Fi names only, so the switch can say Wi-Fi.
    static let lanTitle: LocalizedStringKey = "lan.direct.wifi.enabled"
    static let lan: LocalizedStringKey = "lan.direct.ssid.hint"
    #endif
}

/// A connection method's switch label: its name and one line on what it is for.
struct ConnectionRouteLabel: View {
    let title: Text
    let hint: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            title
            Text(hint)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension PeerRouteState {
    var label: LocalizedStringKey {
        switch self {
        case .off: "peer.routes.off"
        case .enabled: "peer.routes.on"
        case .configured: "peer.routes.configured"
        case .notSetUp: "peer.routes.not.set"
        case .waitingForToken: "peer.routes.waiting"
        case .needsUpdate: "peer.routes.update"
        case .notListed: "peer.routes.unlisted"
        case .checking: "peer.routes.checking"
        case .checkOnConnect: "peer.routes.check.on.connect"
        case .allowed: "peer.routes.allowed"
        case .notDetected: "peer.routes.not.detected"
        case .needsNetwork: "peer.routes.network.required"
        case .unavailable: "peer.routes.unavailable"
        }
    }
}

/// Route settings are per registered peer. A local setting cannot prove remote availability.
@MainActor
struct PeerConnectionRoutes: View {
    @ObservedObject var connections: OutgoingConnections
    let fingerprint: String
    var incoming = false

    private var active: ConnectionRoute? {
        let session: SessionModel?
        #if os(macOS)
        session = incoming ? connections.setup.incomingRegisteredSession(for: fingerprint) : connections.link(for: fingerprint)?.model
        #else
        session = connections.link(for: fingerprint)?.model
        #endif
        return session?.phase == .connected ? session?.registeredConnectionRoute : nil
    }

    var body: some View {
        let local = connections.availableLocalRoutes
        let model = connections.setup
        let push = model.routeState(.apns, for: fingerprint, incoming: incoming)
        let server = model.routeState(.signaling, for: fingerprint, incoming: incoming)
        let cloud = model.routeState(.icloud, for: fingerprint, incoming: incoming)
        let lan = model.routeState(.lan, for: fingerprint, incoming: incoming, localRoutes: local)
        let current = active
        let rows = Group {
            row(Text("signal.settings.title"), "server.rack", server, selected: current == .signaling)
            row(Text("connection.method.push"), "bell", push, selected: current == .apns)
            row(Text(verbatim: "iCloud"), "icloud", cloud, selected: current == .icloud)
            row(Text("connection.lan.title"), "network", lan, selected: current == .lan)
            if incoming || model.role == .phone {
                row(Text("connection.hotspot.title"), "personalhotspot",
                    model.routeState(.hotspot, for: fingerprint, incoming: incoming, localRoutes: local), selected: current == .hotspot)
            }
        }
        let hint = VStack(alignment: .leading, spacing: 6) {
            if push == .notSetUp || push == .needsUpdate {
                if current != nil {
                    Text("peer.routes.push.connected")
                } else if server == .off {
                    Text("peer.routes.push.enable.server")
                } else {
                    Text("peer.routes.push.connect")
                }
            }
            if lan == .needsNetwork { Text("connection.lan.needs.network") }
            Text("peer.routes.local.only")
        }
        .font(.footnote)
        .foregroundStyle(JIKAStyle.muted)
        .fixedSize(horizontal: false, vertical: true)

        #if os(iOS)
        Section {
            rows
        } header: {
            Text("peer.routes.title")
        } footer: {
            hint
        }
        .listRowBackground(JIKAStyle.surface)
        #else
        let methods = [
            server == .configured ? L("signal.server.short") : nil,
            push == .configured ? L("connection.push.title") : nil,
            cloud == .configured ? "iCloud" : nil,
            lan == .allowed ? L("connection.lan.title") : (lan == .checkOnConnect ? L("connection.lan.check") : nil),
            incoming && model.isConnectionRouteEnabled(.hotspot) ? L("connection.hotspot.title") : nil
        ].compactMap { $0 }
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                rows
                hint
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 11)
        } label: {
            HStack(spacing: 10) {
                Text("peer.routes.title").font(.headline).fixedSize()
                Spacer(minLength: 0)
                Text(verbatim: methods.isEmpty ? model.inactiveRouteLabel(for: fingerprint) : methods.joined(separator: " · "))
                    .foregroundStyle(JIKAStyle.muted).multilineTextAlignment(.trailing)
            }
            .frame(maxWidth: .infinity)
        }
        .clickableHeader(insets: EdgeInsets(top: 11, leading: 14, bottom: 11, trailing: 14))
        .accessibilityIdentifier("peer.routes")
        .foregroundStyle(JIKAStyle.ink)
        .dashboardSurface()
        #endif
    }

    private func row(_ title: Text, _ symbol: String, _ state: PeerRouteState, selected: Bool) -> some View {
        LabeledContent {
            let highlight = selected || state == .configured || state == .allowed
            Text(selected ? "peer.routes.in.use" : state.label)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(highlight ? JIKAStyle.accentText : JIKAStyle.muted)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        } label: {
            Label { title } icon: { Image(systemName: symbol) }
                .foregroundStyle(JIKAStyle.ink)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The connection methods with what each is for, then the choice between iCloud and push.
@MainActor
struct ConnectionRouteSettings: View {
    @ObservedObject var model: SessionModel
    private func enabled(_ route: ConnectionRoute) -> Binding<Bool> {
        Binding(get: { route.isEnabled(in: model.cloudPreferences) },
                set: { route.setEnabled($0, in: model.cloudPreferences) })
    }

    var body: some View {
        LANConnectionSettings {
            Toggle(isOn: enabled(.icloud)) {
                ConnectionRouteLabel(title: Text(verbatim: "iCloud"), hint: ConnectionRouteText.icloud)
            }
            .accessibilityIdentifier("settings.connection.icloud")
            Toggle(isOn: enabled(.apns)) {
                ConnectionRouteLabel(title: Text("connection.method.push"), hint: ConnectionRouteText.push)
            }
            .accessibilityIdentifier("settings.connection.apns")
            Toggle(isOn: enabled(.signaling)) {
                ConnectionRouteLabel(title: Text("signal.settings.title"), hint: "signal.settings.hint")
            }
            .accessibilityIdentifier("settings.connection.signaling")
            Toggle(isOn: enabled(.guest)) {
                ConnectionRouteLabel(title: Text("guest.connection.title"), hint: ConnectionRouteText.guest)
            }
            .accessibilityIdentifier("settings.connection.guest")
            Toggle(isOn: enabled(.hotspot)) {
                ConnectionRouteLabel(title: Text("connection.hotspot.enabled"), hint: ConnectionRouteText.hotspot)
            }
            .accessibilityIdentifier("settings.connection.hotspotDirect")
        }
        if enabled(.signaling).wrappedValue {
            SignalingSettings(model: model)
        }
        if enabled(.icloud).wrappedValue && enabled(.apns).wrappedValue {
            Section {
                Picker("connection.method.preferred", selection: $model.prefersAPNsOverICloud) {
                    Text(verbatim: "iCloud").tag(false)
                    Text("connection.method.push").tag(true)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.connection.preferredSignaling")
            } header: {
                Text(enabled(.signaling).wrappedValue ? "signal.other.methods" : "connection.paired.macs.title")
            } footer: {
                Text(enabled(.signaling).wrappedValue ? "signal.other.hint" : "connection.method.fallback.hint")
            }
        }
        Section {
            NATDiagnosticButton(settings: true)
        } footer: {
            Text("nat.entry.hint")
        }
    }
}

@MainActor
struct LANConnectionSettings<OtherRoutes: View>: View {
    @ViewBuilder let otherRoutes: () -> OtherRoutes
    @ObservedObject private var monitor = LANConnectionMonitor.shared
    @StateObject private var location = SSIDLocationAccess()
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var explainingPermission = false
    @State private var enteringManually = false
    @State private var draft = ""
    #if os(macOS)
    private enum EntryType: Hashable { case ssid, gateway }
    @State private var entryType = EntryType.ssid
    @State private var explainingGatewayAccess = false
    @State private var macDraft = ""
    private var addingSSID: Bool { entryType == .ssid }
    private var gatewayDraft: LANGateway? { LANGateway(ip: draft, mac: macDraft) }
    #else
    private let addingSSID = true
    #endif

    private func openLocationSettings() {
        #if os(iOS)
        let url = URL(string: UIApplication.openSettingsURLString)
        #else
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")
        #endif
        if let url { openURL(url) }
    }

    var body: some View {
        Section {
            otherRoutes()
            Toggle(isOn: $monitor.rules.isEnabled) {
                ConnectionRouteLabel(title: Text(ConnectionRouteText.lanTitle), hint: ConnectionRouteText.lan)
            }
            .accessibilityIdentifier("settings.connection.lanDirect")
            .alert("lan.permission.title", isPresented: $explainingPermission) {
                Button("action.cancel", role: .cancel) {}
                Button("lan.permission.continue") {
                    location.requestAfterExplanation()
                }
            } message: {
                #if os(iOS)
                Text("lan.permission.ios")
                #else
                Text("lan.permission.mac")
                #endif
            }
            .onChange(of: location.status) { _, _ in Task { await monitor.refresh() } }
            .task(id: scenePhase) {
                if scenePhase == .active {
                    location.refresh()
                    await monitor.refresh()
                }
            }
            // Turning the switch off only hides the list. The saved entries stay.
            if monitor.rules.isEnabled {
                Group { directNetworks }
                    #if os(macOS)
                    .padding(.leading, 16)
                    #endif
            }
        } header: {
            Text("connection.routes.title")
        } footer: {
            Text("connection.routes.hint")
        }
    }

    @ViewBuilder
    private var directNetworks: some View {
        let status = LANDirectStatus(allowed: !monitor.allowedInterfaces.isEmpty,
                                     currentSSIDs: monitor.currentSSIDs, rules: monitor.rules)
        Label {
            Text(status.message)
        } icon: {
            Image(systemName: status.qualifies ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(status.qualifies ? JIKAStyle.accentText : JIKAStyle.muted)
        }
        #if os(iOS)
        .font(.subheadline)
        #endif
        .accessibilityIdentifier("settings.connection.lanStatus")
        registeredNetworks
        locationPermission
        currentNetworks
        manualEntry
        #if os(macOS)
        gatewayAccess
        #endif
    }

    @ViewBuilder
    private var registeredNetworks: some View {
        ForEach(monitor.rules.ssids, id: \.utf8Data) { ssid in
            entryRow(ssid, symbol: "wifi",
                     current: monitor.currentSSIDs.contains { $0.utf8.elementsEqual(ssid.utf8) }) {
                monitor.rules.removeSSID(ssid)
            }
        }
        #if os(macOS)
        ForEach(monitor.rules.gateways, id: \.self) { gateway in
            entryRow(gateway.displayName, symbol: "wifi.router",
                     current: monitor.currentGateways.contains(gateway)) {
                monitor.rules.remove(gateway)
            }
        }
        ForEach(monitor.rules.legacyGatewayIPs, id: \.self) { ip in
            entryRow(ip, symbol: "wifi.router", current: false) { monitor.rules.removeLegacyGateway(ip: ip) }
        }
        if !monitor.rules.legacyGatewayIPs.isEmpty {
            Text("lan.gateway.legacy").font(.footnote).foregroundStyle(.secondary)
        }
        #endif
    }

    @ViewBuilder
    private var locationPermission: some View {
        if location.status != .granted && (addingSSID || !monitor.rules.ssids.isEmpty) {
            Text("lan.permission.required").font(.footnote).foregroundStyle(.secondary)
            if location.status != .denied {
                Button("lan.permission.review") { explainingPermission = true }
            }
            if location.status == .denied || location.status == .reduced {
                Button("settings.open", action: openLocationSettings)
            }
        }
    }

    // The network this device is on now can be added without typing, so it comes before manual entry.
    @ViewBuilder
    private var currentNetworks: some View {
        ForEach(monitor.currentSSIDs.filter(monitor.rules.canAddSSID), id: \.utf8Data) { ssid in
            Button {
                Task {
                    await monitor.refresh()
                    guard monitor.rules.isEnabled,
                          monitor.currentSSIDs.contains(where: { $0.utf8.elementsEqual(ssid.utf8) }) else { return }
                    monitor.rules.addSSID(ssid)
                }
            } label: { Label(.lanAddCurrentSsid(ssid), systemImage: "plus.circle") }
            #if os(macOS)
            .buttonStyle(JIKAPrimaryButtonStyle())
            #endif
        }
        #if os(macOS)
        if monitor.rules.canReadGateways {
            ForEach(monitor.currentGateways.filter { !monitor.rules.gateways.contains($0) }, id: \.self) { gateway in
                Button {
                    Task {
                        await monitor.refresh()
                        guard monitor.rules.canReadGateways, monitor.currentGateways.contains(gateway) else { return }
                        monitor.rules.add(gateway)
                    }
                } label: { Label(.lanAddCurrentGateway(gateway.displayName), systemImage: "plus.circle") }
                .buttonStyle(JIKAPrimaryButtonStyle())
            }
            if monitor.currentGateways.isEmpty {
                Text("lan.gateway.unavailable").font(.footnote).foregroundStyle(.secondary)
            }
        }
        #endif
        if monitor.currentSSIDs.isEmpty && monitor.allowedInterfaces.isEmpty && location.status == .granted {
            Text("lan.ssid.unavailable").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var manualEntry: some View {
        #if os(macOS)
        DisclosureGroup("lan.manual.add", isExpanded: $enteringManually) {
            Picker("lan.entry.type", selection: $entryType) {
                Text("lan.ssid.name").tag(EntryType.ssid)
                Text("lan.gateway.name").tag(EntryType.gateway)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.connection.lanEntryType")
            .onChange(of: entryType) { _, selected in
                draft = ""
                macDraft = ""
                if selected == .gateway && monitor.rules.isEnabled && !monitor.rules.gatewayAccessGranted {
                    explainingGatewayAccess = true
                }
            }
            if addingSSID { ssidField } else if monitor.rules.gatewayAccessGranted { gatewayFields }
        }
        .clickableHeader()
        .accessibilityIdentifier("settings.connection.lanManual")
        #else
        Button { enteringManually.toggle() } label: { Label("lan.ssid.add", systemImage: "plus") }
            .accessibilityValue(enteringManually ? L("disclosure.expanded") : L("disclosure.collapsed.label"))
            .accessibilityIdentifier("settings.connection.lanAdd")
        if enteringManually { ssidField }
        #endif
    }

    private var ssidField: some View {
        HStack {
            TextField("lan.ssid.name", text: $draft)
                .accessibilityIdentifier("settings.connection.lanEntry")
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit(addSSID)
            Button("action.add", action: addSSID).disabled(!monitor.rules.canAddSSID(draft))
        }
    }

    private func addSSID() {
        if monitor.rules.addSSID(draft) { draft = "" }
    }

    #if os(macOS)
    private var gatewayFields: some View {
        HStack {
            VStack(alignment: .leading) {
                TextField("lan.gateway.input", text: $draft)
                    .accessibilityIdentifier("settings.connection.lanEntry")
                TextField("lan.gateway.mac", text: $macDraft)
                    .accessibilityIdentifier("settings.connection.lanMAC")
            }
            .autocorrectionDisabled()
            .onSubmit(addGateway)
            Button("action.add", action: addGateway)
                .disabled(gatewayDraft.map(monitor.rules.gateways.contains) ?? true)
        }
    }

    private func addGateway() {
        if let gatewayDraft, monitor.rules.add(gatewayDraft) {
            draft = ""
            macDraft = ""
        }
    }

    // Always offered while direct connections are on: a wired network can only be added through its gateway.
    private var gatewayAccess: some View {
        Button(monitor.rules.gatewayAccessGranted ? L("lan.gateway.revoke") : L("lan.gateway.access")) {
            if monitor.rules.gatewayAccessGranted {
                monitor.rules.gatewayAccessGranted = false
            } else {
                explainingGatewayAccess = true
            }
        }
        .accessibilityIdentifier("settings.connection.gatewayAccess")
        .alert("lan.gateway.permission.title", isPresented: $explainingGatewayAccess) {
            Button("action.cancel", role: .cancel) {}
            Button("lan.gateway.permission.allow") {
                guard monitor.rules.isEnabled else { return }
                monitor.rules.gatewayAccessGranted = true
                entryType = .gateway
            }
        } message: {
            Text("lan.gateway.permission.message")
        }
    }
    #endif

    private func entryRow(_ label: String, symbol: String, current: Bool, remove: @escaping () -> Void) -> some View {
        HStack {
            #if os(macOS)
            // The Mac lists Wi-Fi names and gateways together.
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
            #endif
            Text(verbatim: label)
            Spacer()
            if current {
                Text("lan.entry.current")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(JIKAStyle.accentText)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(JIKAStyle.accentSoft, in: Capsule())
                    .fixedSize()
            }
            Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(.lanRemoveEntry(label)))
        }
    }
}

private extension String {
    var utf8Data: Data { Data(utf8) }
}
