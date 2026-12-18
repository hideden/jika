import SwiftUI
import UserNotifications

/// Subscription is per pairing. Only an explicit action on the iPhone may
/// prompt for notification permission or start sending a signed alert grant.
struct TerminalAlertToggle: View {
    @ObservedObject var model: SessionModel
    @AppStorage(ConnectionRoute.apns.preferenceKey) private var pushEnabled = true
    @Environment(\.scenePhase) private var phase
    @State private var requesting = false
    @State private var denied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(get: { model.terminalAlertsEnabled }, set: change)) {
                HStack {
                    Label("terminal.alerts.title", systemImage: model.terminalAlertsEnabled ? "bell.fill" : "bell")
                    if requesting || model.savingTerminalAlerts { ProgressView().controlSize(.small) }
                }
            }
            .font(.body)
            .foregroundStyle(.primary)
            .disabled(requesting || model.savingTerminalAlerts || (!pushEnabled && !model.terminalAlertsEnabled))
            .accessibilityIdentifier("terminal.alerts.enabled")
            if !pushEnabled {
                Text("terminal.alerts.route")
            } else if denied {
                Text("terminal.alerts.denied")
                Button("terminal.alerts.settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } else if let error = model.terminalAlertError {
                Text(verbatim: error).foregroundStyle(.orange)
            } else {
                Text("terminal.alerts.description")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .task(id: phase) {
            if phase == .active {
                denied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
            }
        }
    }

    private func change(_ enabled: Bool) {
        guard enabled else {
            model.setTerminalAlerts(false)
            return
        }
        requesting = true
        let connection = model.connectedAt
        Task { @MainActor in
            defer { requesting = false }
            let allowed = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            denied = allowed != true
            guard allowed == true, pushEnabled, model.connectedAt == connection else { return }
            if !model.pushDeviceTokenAvailable {
                UIApplication.shared.registerForRemoteNotifications()
                let deadline = ContinuousClock.now + .seconds(8)
                while !model.pushDeviceTokenAvailable, ContinuousClock.now < deadline {
                    guard pushEnabled, model.connectedAt == connection, model.supportsTerminalAlerts else { return }
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
            }
            if model.connectedAt == connection { model.setTerminalAlerts(true) }
        }
    }
}
