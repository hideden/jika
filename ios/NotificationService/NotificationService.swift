import UserNotifications
#if !JIKA_NOTIFICATION_EXTENSION
@testable import JIKA
#endif

/// No network calls, UI, or access to the main app's pairing keys. A missing
/// key or failed verification leaves the original localized alert untouched.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var pending: ((UNNotificationContent) -> Void)?
    private var original: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let content = request.content
        lock.withLock {
            original = content
            pending = contentHandler
        }
        let info = content.userInfo
        guard content.categoryIdentifier == "JIKA_TERMINAL", let kind = info["kind"] as? String,
              kind == "terminal-done" || kind == "terminal-notice",
              let preview = info["p"] as? String, let signal = info["s"] as? String,
              let message = try? TerminalNotificationPreview.open(preview, signal: signal, key: TerminalPreviewKeyStore.read),
              let updated = content.mutableCopy() as? UNMutableNotificationContent else {
            finish()
            return
        }
        updated.body = message
        finish(updated)
    }

    override func serviceExtensionTimeWillExpire() {
        finish()
    }

    private func finish(_ updated: UNNotificationContent? = nil) {
        let (handler, content) = lock.withLock {
            defer { pending = nil; original = nil }
            return (pending, updated ?? original)
        }
        if let content { handler?(content) }
    }
}
