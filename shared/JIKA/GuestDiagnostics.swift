import Combine
import Foundation

/// A single process-wide timeline shared by all windows and sessions.
final class DebugLogStore: ObservableObject, @unchecked Sendable {
    struct Entry: Identifiable, Sendable {
        let id: UInt64
        let line: String
    }

    static let shared: DebugLogStore = {
        // Previously Debug builds left an automatic trace here. Never import it into a new session.
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent("JIKA/guest-events.log"))
        }
        return DebugLogStore()
    }()

    private let capacity = 1_000
    private let lock = NSLock()
    private var buffer: [Entry] = []
    private var oldest = 0
    private var sequence: UInt64 = 0
    private var notificationPending = false
    let objectWillChange = ObservableObjectPublisher()

    var entries: [Entry] {
        lock.withLock {
            guard oldest != 0 else { return buffer }
            return Array(buffer[oldest...]) + buffer[..<oldest]
        }
    }

    /// Supply fixed event names and validated diagnostic fields only, never payloads or key material.
    func record(_ message: String, at date: Date = .now) {
        guard !message.isEmpty, message.utf8.count <= 1_024,
              message.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else { return }
        let line = "\(date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))) \(message)"
        let notify = lock.withLock {
            sequence += 1
            let entry = Entry(id: sequence, line: line)
            if buffer.count < capacity {
                buffer.append(entry)
            } else {
                buffer[oldest] = entry
                oldest = (oldest + 1) % capacity
            }
            guard !notificationPending else { return false }
            notificationPending = true
            return true
        }
        if notify {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.notificationPending = false }
                self.objectWillChange.send()
            }
        }
    }

    func exportText() -> String {
        let bundle = Bundle.main
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "JIKA"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        #if os(macOS)
        let platform = "macOS"
        #else
        let platform = "iOS"
        #endif
        let header = ["JIKA debug log", "App: \(name) \(version) (build \(build))",
                      "OS: \(platform) \(ProcessInfo.processInfo.operatingSystemVersionString)",
                      "Exported: \(Date.now.ISO8601Format())", ""]
        return (header + entries.map(\.line)).joined(separator: "\n") + "\n"
    }
}

/// Connection lifecycle events from both native code and the WebKit transport.
enum GuestDiagnostics {
    @MainActor static func receivedPush(_ info: [AnyHashable: Any]) {
        var fields = ["push.notification.received"]
        if let kind = info["kind"] as? String, ["answer", "enrollment-reply"].contains(kind) {
            fields.append("kind=\(kind)")
            if let value = info["session"] as? String, let session = UUID(uuidString: value) {
                fields.append("session=\(session)")
            }
        } else if let exchange = KeyExchangeNotice(userInfo: info) {
            fields.append("kind=exchange invite=\(exchange.id) attempt=\(exchange.attempt)")
        } else {
            fields.append(info["s"] is String ? "kind=offer" : "kind=other")
        }
        if let local = KeyExchangeBridge.localRegistration,
           let destination = APNSGateway.diagnosticDestinationID(token: local.token, environment: local.environment) {
            fields.append("destination=\(destination.uppercased())")
        }
        DebugLogStore.shared.record(fields.joined(separator: " "))
    }

    // Call sites pass fixed event names or validated protocol enums and numeric
    // error codes. Never record screen frames, input, user/device names, or SDP.
    static func record(_ event: String) {
        guard !event.isEmpty, event.utf8.count <= 240, event.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                [32, 45, 46, 47, 58, 61, 95].contains(byte)
        }) else { return }
        DebugLogStore.shared.record(event)
    }
}
