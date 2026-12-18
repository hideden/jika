import SwiftUI

/// Only local PTYs own this preference. Keep the close and drag targets separate.
struct MacTerminalBell: View {
    @ObservedObject var terminal: LocalTerminalSession
    let model: SessionModel
    let position: Int
    let hovered: Bool
    @State private var overBell = false

    var body: some View {
        if terminal.canNotify {
            let enabled = terminal.notificationsEnabled
            let label = L(enabled ? "terminal.bell.disable" : "terminal.bell.enable")
            Button {
                terminal.notificationsEnabled.toggle()
            } label: {
                Image(systemName: enabled ? "bell.fill" : "bell")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(enabled ? JIKAStyle.brandGreen : overBell ? JIKAStyle.ink : JIKAStyle.muted)
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(overBell ? 0.11 : 0), in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { overBell = $0 }
            .opacity(enabled || hovered ? 1 : 0)
            .allowsHitTesting(enabled || hovered)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(enabled ? "terminal.bell.on" : "terminal.bell.off"))
            .accessibilityIdentifier("terminal.workspace.tab.\(position).bell")
            .help(Text(verbatim: label + "\n" + destinationHint))
        }
    }

    private var destinationHint: String {
        guard hovered else { return L("terminal.bell.hint") }
        let names = model.deviceListPeople.flatMap(\.devices).filter {
            $0.receivesTerminalNotifications && model.terminalNotificationRoute(for: $0.id) != nil
        }.map(\.displayName)
        return ([L("terminal.bell.local")] + names).formatted(.list(type: .and))
    }
}

struct MacTerminalDeviceToggle: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var session: SessionModel
    let peer: String

    var body: some View {
        let device = model.terminalPerson(for: peer)?.devices.first { $0.id == peer }
        let enabled = device?.receivesTerminalNotifications == true
        let delivery = TerminalNotificationPreference(model: model, peer: peer).delivery
        let ready = delivery == .push || delivery == .live
        let phone = device?.terminalAlertGrant != nil || model.personalDevices.first { $0.id == peer }?.kind == .phone
        let hint = L(phone ? "terminal.recipient.phone" : "terminal.recipient.hint")
        Toggle(isOn: Binding(get: { enabled },
                             set: { model.setReceiverTerminalNotifications($0, for: peer) })) {
            HStack(spacing: 4) {
                Image(systemName: ready ? "bell.fill" : "bell")
                    .foregroundStyle(ready ? JIKAStyle.brandGreen : JIKAStyle.muted)
                    .accessibilityHidden(true)
                Text(enabled && !ready ? "terminal.recipient.waiting" : "terminal.recipient.title")
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .disabled(device?.isListed != true)
        .help(Text(verbatim: hint))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityIdentifier("receive.terminal.notifications")
    }
}
