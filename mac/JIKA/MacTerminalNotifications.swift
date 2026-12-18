import SwiftUI
import UserNotifications

/// Local notifications only. A random request identifier indexes a short-lived
/// in-process action. No remote push or URL can supply a tab, command or peer.
@MainActor
final class MacTerminalNotifications: ObservableObject {
    static let shared = MacTerminalNotifications()
    nonisolated static let category = "JIKA_LOCAL_TERMINAL"

    struct Banner: Identifiable {
        let id: String
        let title: String
        let body: String
    }

    private struct Action {
        let id: String
        let open: @MainActor () -> Void
    }

    private var actions: [Action] = []
    @Published private(set) var fallback: Banner?
    var submit: (UNNotificationRequest) async throws -> Bool = { request in
        guard MacConnectionNotice.enabled else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { return false }
        } else if settings.authorizationStatus == .denied || settings.alertSetting == .disabled {
            return false
        }
        try await center.add(request)
        return true
    }

    func post(_ notice: TerminalNotice, from name: String?, open: @escaping @MainActor () -> Void) async {
        guard notice.isValid else { return }
        let content = UNMutableNotificationContent()
        let source = LocalTerminalSession.displayTitle(name) ?? L("terminal.bell.local")
        content.title = notice.action == nil ? source + " · " + L("terminal.title") : source
        content.body = notice.message ?? notice.action?.defaultMessage ?? Self.body(for: notice.status)
        content.categoryIdentifier = Self.category
        content.sound = .default
        let id = UUID().uuidString
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        if actions.count >= 256 { actions.removeFirst() }
        actions.append(Action(id: id, open: open))
        if (try? await submit(request)) != true {
            // System banners may be disabled. A visible workspace still provides a way back.
            if let previous = fallback { dismiss(previous.id) }
            fallback = Banner(id: id, title: content.title, body: content.body)
        }
    }

    func handles(_ id: String) -> Bool { actions.contains { $0.id == id } }

    func dismiss(_ id: String) {
        actions.removeAll { $0.id == id }
        if fallback?.id == id { fallback = nil }
    }

    func open(_ id: String) {
        guard let action = actions.first(where: { $0.id == id }) else { return }
        dismiss(id)
        action.open()
    }

    private static func body(for status: TerminalProgramStatus) -> String {
        switch status {
        case .done: L("notification.terminal.done")
        case .permission: L("notification.terminal.permission")
        case .waiting: L("notification.terminal.waiting")
        case .question: L("notification.terminal.question")
        case .auth: L("notification.terminal.auth")
        case .error: L("notification.terminal.error")
        case .idle, .working: status.label
        }
    }
}

struct MacTerminalNotificationBanner: View {
    @ObservedObject var notices: MacTerminalNotifications

    var body: some View {
        if let banner = notices.fallback {
            HStack(alignment: .top, spacing: 8) {
                Button { notices.open(banner.id) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bell.fill").foregroundStyle(JIKAStyle.brandGreen)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: banner.title).font(.headline).lineLimit(1)
                            Text(verbatim: banner.body).font(.callout).lineLimit(3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                Button { notices.dismiss(banner.id) } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("action.close")
            }
            .buttonStyle(.plain)
            .foregroundStyle(JIKAStyle.ink)
            .padding(12)
            .frame(width: 320)
            .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(JIKAStyle.separatorStrong) }
            .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
            .padding(14)
            .task(id: banner.id) {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                notices.dismiss(banner.id)
            }
        }
    }
}
