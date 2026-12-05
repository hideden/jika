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

@MainActor
struct LANConnectionSettings<OtherRoutes: View>: View {
    @ViewBuilder let otherRoutes: () -> OtherRoutes
    @ObservedObject private var monitor = LANConnectionMonitor.shared
    @StateObject private var location = SSIDLocationAccess()
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var explainingPermission = false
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
            Toggle("lan.direct.enabled", isOn: $monitor.rules.isEnabled)
                .accessibilityIdentifier("settings.connection.lanDirect")
        } header: {
            Text("connection.routes.title")
        } footer: {
            #if os(macOS)
            Text("lan.direct.hint")
            #else
            Text("lan.direct.ssid.hint")
            #endif
        }

        Section("lan.ssid.name") {
            if monitor.rules.ssids.isEmpty { Text("lan.list.empty").foregroundStyle(.secondary) }
            ForEach(monitor.rules.ssids, id: \.utf8Data) { ssid in
                entryRow(ssid) { monitor.rules.removeSSID(ssid) }
            }
            if monitor.rules.isEnabled && location.status != .granted &&
                (addingSSID || !monitor.rules.ssids.isEmpty) {
                Text("lan.permission.required").font(.footnote).foregroundStyle(.secondary)
                if location.status != .denied {
                    Button("lan.permission.review") { explainingPermission = true }
                }
                if location.status == .denied || location.status == .reduced {
                    Button("settings.open", action: openLocationSettings)
                }
            }
        }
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

        #if os(macOS)
        gatewaySection
        Section {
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
            if addingSSID { ssidEditor } else { gatewayEditor }
        }
        #else
        Section { ssidEditor }
        #endif
    }

    @ViewBuilder
    private var ssidEditor: some View {
        if monitor.rules.isEnabled {
            ForEach(monitor.currentSSIDs.filter(monitor.rules.canAddSSID), id: \.utf8Data) { ssid in
                Button {
                    Task {
                        await monitor.refresh()
                        guard monitor.rules.isEnabled, addingSSID,
                              monitor.currentSSIDs.contains(where: { $0.utf8.elementsEqual(ssid.utf8) }) else { return }
                        monitor.rules.addSSID(ssid)
                    }
                } label: { Label(.lanAddCurrentSsid(ssid), systemImage: "plus.circle") }
            }
            if monitor.currentSSIDs.isEmpty && location.status == .granted {
                Text("lan.ssid.unavailable").font(.footnote).foregroundStyle(.secondary)
            }
        }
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
    private var gatewaySection: some View {
        Section {
            if monitor.rules.gateways.isEmpty && monitor.rules.legacyGatewayIPs.isEmpty {
                Text("lan.list.empty").foregroundStyle(.secondary)
            }
            ForEach(monitor.rules.gateways, id: \.self) { gateway in
                entryRow(gateway.displayName) { monitor.rules.remove(gateway) }
            }
            ForEach(monitor.rules.legacyGatewayIPs, id: \.self) { ip in
                entryRow(ip) { monitor.rules.removeLegacyGateway(ip: ip) }
            }
            if !monitor.rules.legacyGatewayIPs.isEmpty {
                Text("lan.gateway.legacy").font(.footnote).foregroundStyle(.secondary)
            }
            if monitor.rules.isEnabled && (entryType == .gateway || monitor.rules.gatewayAccessGranted ||
                !monitor.rules.gateways.isEmpty || !monitor.rules.legacyGatewayIPs.isEmpty) {
                Button(monitor.rules.gatewayAccessGranted ? L("lan.gateway.revoke") : L("lan.gateway.access")) {
                    if monitor.rules.gatewayAccessGranted {
                        monitor.rules.gatewayAccessGranted = false
                    } else {
                        explainingGatewayAccess = true
                    }
                }
                .accessibilityIdentifier("settings.connection.gatewayAccess")
            }
        } header: {
            Text("lan.gateway.name")
        }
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

    @ViewBuilder
    private var gatewayEditor: some View {
        if monitor.rules.canReadGateways {
            ForEach(monitor.currentGateways.filter { !monitor.rules.gateways.contains($0) }, id: \.self) { gateway in
                Button {
                    Task {
                        await monitor.refresh()
                        guard monitor.rules.canReadGateways, entryType == .gateway,
                              monitor.currentGateways.contains(gateway) else { return }
                        monitor.rules.add(gateway)
                    }
                } label: { Label(.lanAddCurrentGateway(gateway.displayName), systemImage: "plus.circle") }
            }
            if monitor.currentGateways.isEmpty {
                Text("lan.gateway.unavailable").font(.footnote).foregroundStyle(.secondary)
            }
        }
        if !monitor.rules.isEnabled || monitor.rules.gatewayAccessGranted {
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
    }

    private func addGateway() {
        if let gatewayDraft, monitor.rules.add(gatewayDraft) {
            draft = ""
            macDraft = ""
        }
    }
    #endif

    private func entryRow(_ label: String, remove: @escaping () -> Void) -> some View {
        HStack {
            Text(verbatim: label)
            Spacer()
            Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(.lanRemoveEntry(label)))
        }
    }
}

private extension String {
    var utf8Data: Data { Data(utf8) }
}
