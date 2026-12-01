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
struct LANConnectionSettings: View {
    @ObservedObject private var monitor = LANConnectionMonitor.shared
    @StateObject private var location = SSIDLocationAccess()
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var explainingPermission = false
    @State private var draft = ""

    private var mode: LANConnectionRules.Mode { monitor.rules.mode }
    private var entries: [String] { mode == .ssid ? monitor.rules.ssids : monitor.rules.gateways }
    private var current: [String] { mode == .ssid ? monitor.currentSSIDs : monitor.currentGateways }
    private var suggestions: [String] { current.compactMap { monitor.rules.valueToAdd($0, for: mode) } }

    private func setSelection(enabled: Bool, mode: LANConnectionRules.Mode) {
        if enabled && mode == .ssid && location.status != .granted {
            explainingPermission = true
        } else {
            applySelection(enabled: enabled, mode: mode)
        }
    }

    private func applySelection(enabled: Bool, mode: LANConnectionRules.Mode) {
        var rules = monitor.rules
        rules.isEnabled = enabled
        rules.mode = mode
        monitor.rules = rules
    }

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
            Toggle("lan.direct.enabled", isOn: Binding(get: { monitor.rules.isEnabled }, set: {
                setSelection(enabled: $0, mode: mode)
            }))
            .accessibilityIdentifier("settings.connection.lanDirect")
            Picker("lan.match.method", selection: Binding(get: { mode }, set: {
                setSelection(enabled: monitor.rules.isEnabled, mode: $0)
            })) {
                Text("lan.match.ssid").tag(LANConnectionRules.Mode.ssid)
                Text("lan.match.gateway").tag(LANConnectionRules.Mode.gateway)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.connection.lanMatch")

            if monitor.rules.isEnabled {
                if mode == .ssid && location.status != .granted {
                    Text("lan.permission.required").font(.footnote).foregroundStyle(.secondary)
                    if location.status != .denied {
                        Button("lan.permission.review") { explainingPermission = true }
                    }
                    if location.status == .denied || location.status == .reduced {
                        Button("settings.open", action: openLocationSettings)
                    }
                }
                networkList
            }
        } footer: {
            if monitor.rules.isEnabled {
                if mode == .ssid { Text("lan.ssid.hint") } else { Text("lan.gateway.hint") }
            }
        }
        .alert("lan.permission.title", isPresented: $explainingPermission) {
            Button("action.cancel", role: .cancel) {}
            Button(location.status == .denied ? L("settings.open") : L("lan.permission.continue")) {
                applySelection(enabled: true, mode: .ssid)
                if location.status == .denied { openLocationSettings() } else { location.requestAfterExplanation() }
            }
        } message: {
            #if os(iOS)
            Text("lan.permission.ios")
            #else
            Text("lan.permission.mac")
            #endif
        }
        .onChange(of: mode) { _, _ in draft = "" }
        .onChange(of: location.status) { _, _ in Task { await monitor.refresh() } }
        .task(id: scenePhase) {
            if scenePhase == .active {
                location.refresh()
                await monitor.refresh()
            }
        }
    }

    @ViewBuilder
    private var networkList: some View {
        ForEach(entries, id: \.utf8Data) { value in
            HStack {
                Text(verbatim: value)
                Spacer()
                Button(role: .destructive) {
                    monitor.rules.remove(value, for: mode)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(.lanRemoveEntry(value)))
            }
        }
        ForEach(suggestions, id: \.utf8Data) { value in
            Button {
                let selectedMode = mode
                Task {
                    await monitor.refresh()
                    guard monitor.rules.isEnabled, selectedMode == mode,
                          current.contains(where: { $0.utf8.elementsEqual(value.utf8) }) else { return }
                    monitor.rules.add(value, for: selectedMode)
                }
            } label: {
                Label {
                    Text(mode == .ssid ? .lanAddCurrentSsid(value) : .lanAddCurrentGateway(value))
                } icon: {
                    Image(systemName: "plus.circle")
                }
            }
        }
        if current.isEmpty && (mode == .gateway || location.status == .granted) {
            Text(mode == .ssid ? L("lan.ssid.unavailable") : L("lan.gateway.unavailable"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        HStack {
            TextField(mode == .ssid ? L("lan.ssid.input") : L("lan.gateway.input"), text: $draft)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(mode == .ssid ? .default : .asciiCapable)
                #endif
                .onSubmit(addDraft)
                .accessibilityIdentifier("settings.connection.lanEntry")
            Button("action.add", action: addDraft)
                .disabled(monitor.rules.valueToAdd(draft, for: mode) == nil)
        }
    }

    private func addDraft() {
        if monitor.rules.add(draft, for: mode) { draft = "" }
    }
}

private extension String {
    var utf8Data: Data { Data(utf8) }
}
