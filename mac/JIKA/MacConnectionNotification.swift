import AppKit
import SwiftUI
import UserNotifications

enum MacConnectionNotice: Equatable, Sendable {
    case connectionRequest(String), connectionReply(UUID)
    case registrationRequest, registrationReply, guestRequest, guestReply

    enum RegistrationSource: String {
        case startup, retry
    }

    @MainActor
    static func registerForPush(from source: RegistrationSource) {
        guard ConnectionRoute.apns.isEnabled() else { return }
        let types: NSApplication.RemoteNotificationType = [.alert]
        GuestDiagnostics.record("push.registration.requested source=\(source.rawValue) types=\(types.rawValue)")
        NSApp.registerForRemoteNotifications(matching: types)
    }

    func isEnabled(in defaults: UserDefaults) -> Bool {
        guard ConnectionRoute.apns.isEnabled(in: defaults) else { return false }
        switch self {
        case .guestRequest, .guestReply: return ConnectionRoute.guest.isEnabled(in: defaults)
        default: return true
        }
    }

    enum Category: String, CaseIterable {
        case connectionRequest = "JIKA_CONNECTION_REQUEST"
        case connectionReply = "JIKA_CONNECTION_REPLY"
        case registrationRequest = "JIKA_REGISTRATION_REQUEST"
        case registrationReply = "JIKA_REGISTRATION_REPLY"
        case guestRequest = "JIKA_GUEST_REQUEST"
        case guestReply = "JIKA_GUEST_REPLY"
    }

    static let reviewID = "JIKA_REVIEW_CONNECTION"
    static let rejectID = "JIKA_REJECT_CONNECTION"

    static var enabled: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1" { return false }
        #endif
        return true
    }

    /// Opens Notifications in System Settings on this app's entry, or on the list if the entry cannot be addressed.
    static var systemSettingsURL: URL {
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        return Bundle.main.bundleIdentifier.flatMap { URL(string: "\(pane)?id=\($0)") } ?? URL(string: pane)!
    }

    init?(info: [AnyHashable: Any]) {
        guard let aps = info["aps"] as? [String: Any], let value = aps["category"] as? String,
              let category = Category(rawValue: value) else { return nil }
        if info["x"] != nil {
            guard info["kind"] == nil, info["s"] == nil, let exchange = KeyExchangeNotice(userInfo: info) else { return nil }
            switch (category, exchange.mode, exchange.isAnswer) {
            case (.registrationRequest, .registration, false): self = .registrationRequest
            case (.registrationReply, .registration, true): self = .registrationReply
            case (.guestRequest, .guest, false): self = .guestRequest
            case (.guestReply, .guest, true): self = .guestReply
            default: return nil
            }
        } else {
            guard let signal = info["s"] as? String, !signal.isEmpty, signal.utf8.count <= 4096 else { return nil }
            switch category {
            case .connectionRequest where info["kind"] == nil && signal.hasPrefix("PLS1."):
                self = .connectionRequest(signal)
            case .connectionReply where info["kind"] as? String == "answer" && signal.hasPrefix("PLS1."):
                guard let session = info["session"] as? String, let id = UUID(uuidString: session) else { return nil }
                self = .connectionReply(id)
            case .registrationReply where info["kind"] as? String == "enrollment-reply":
                guard let session = info["session"] as? String, UUID(uuidString: session) != nil else { return nil }
                self = .registrationReply
            default: return nil
            }
        }
    }

    static var categories: Set<UNNotificationCategory> {
        let review = UNNotificationAction(identifier: reviewID, title: L("action.review"), options: [.foreground])
        let reject = UNNotificationAction(identifier: rejectID, title: L("action.decline"), options: [.destructive, .authenticationRequired])
        return Set(Category.allCases.map { category in
            UNNotificationCategory(identifier: category.rawValue, actions: category == .connectionRequest ? [review, reject] : [review],
                                   intentIdentifiers: [], options: [])
        })
    }
}

@MainActor
struct MacConnectionRequestReview: View {
    @ObservedObject var model: SessionModel
    let signal: String
    let openPermissions: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("connection.request.title", systemImage: "arrow.down.left").font(.headline)
            let session = model.incomingPushSession(matching: signal) ?? model
            if let exchange = session.incomingPushExchange, exchange.matchesNotificationSignal(signal) {
                let peer = exchange.peerFingerprint
                let active = session.canRejectIncomingPushOffer(matching: signal)
                let name = model.rememberedDisplayName(for: peer)
                    ?? model.deviceListPeople.lazy.compactMap { $0.devices.first { $0.id == peer }?.displayName }.first
                    ?? L(.deviceGeneratedName(String(peer.prefix(8))))
                Text(verbatim: name).font(.title2.weight(.semibold))
                if active {
                    if session.phase == .connected {
                        Text("connection.incoming.mac.title")
                        ConnectionDetailsButton { ConnectionDetailsView(model: session, peerName: name) }
                    } else if case .accepted = exchange.answer {
                        ProgressView("connection.progress.establishing").controlSize(.small)
                    } else {
                        ProgressView("connection.response.preparing").controlSize(.small)
                    }
                    Button(session.phase == .connected ? L("connection.disconnect") : L("action.decline"), role: .destructive) {
                        Task { await model.rejectIncomingPushOffer(matching: signal) }
                    }
                    .buttonStyle(MacDashboardToolbarButton())
                    .accessibilityIdentifier("push.review.reject")
                } else {
                    Text("notification.connection.inactive").foregroundStyle(JIKAStyle.muted)
                }
            } else {
                Text("notification.connection.inactive").foregroundStyle(JIKAStyle.muted)
            }
            Divider()
            Button("permissions.open", action: openPermissions)
                .buttonStyle(MacDashboardToolbarButton())
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(JIKAStyle.ink)
        .background(JIKAStyle.canvas)
    }
}
