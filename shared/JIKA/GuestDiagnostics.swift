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
    private let byteCapacity = 8_000_000
    private let detailCapacity = 512 * 1024
    private let lock = NSLock()
    private var buffer: [Entry] = []
    private var bufferBytes = 0
    private var sequence: UInt64 = 0
    private var notificationPending = false
    /// The device's time zone setting. Each time carries its UTC offset, so a Mac's
    /// and an iPhone's logs line up even when their settings differ.
    private let timeZone: TimeZone
    let objectWillChange = ObservableObjectPublisher()

    init(timeZone: TimeZone = .autoupdatingCurrent) {
        self.timeZone = timeZone
    }

    static func timestamp(_ date: Date, in timeZone: TimeZone, fractionalSeconds: Bool = true) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: fractionalSeconds,
                                               timeZone: timeZone))
    }

    var entries: [Entry] {
        lock.withLock { buffer }
    }

    /// Supply fixed event names and validated diagnostic fields only, never payloads or key material.
    func record(_ message: String, at date: Date = .now) {
        recordConnection(message, detail: nil, at: date)
    }

    /// Connection details can contain network addresses, SDP, and WebRTC statistics.
    func recordConnection(_ message: String, detail: String?, at date: Date = .now) {
        guard !message.isEmpty, message.utf8.count <= 1_024,
              message.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else { return }
        var line = "\(Self.timestamp(date, in: timeZone)) \(message)"
        if let detail, !detail.isEmpty {
            let bytes = detail.utf8
            let text = String(decoding: bytes.prefix(detailCapacity), as: UTF8.self)
            let controls = CharacterSet.controlCharacters
            for row in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                line += "\n  "
                for scalar in row.unicodeScalars {
                    if controls.contains(scalar), scalar != "\t" {
                        line += "\\u{\(String(scalar.value, radix: 16))}"
                    } else {
                        line.unicodeScalars.append(scalar)
                    }
                }
            }
            if bytes.count > detailCapacity { line += "\n  [connection details truncated]" }
        }
        let size = line.utf8.count + 1
        let notify = lock.withLock {
            sequence += 1
            buffer.append(Entry(id: sequence, line: line))
            bufferBytes += size
            while buffer.count > capacity || bufferBytes > byteCapacity {
                bufferBytes -= buffer.removeFirst().line.utf8.count + 1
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

    func exportText(at date: Date = .now) -> String {
        #if os(macOS)
        let platform = "macOS"
        #else
        let platform = "iOS"
        #endif
        let header = ["JIKA debug log", "App: \(JIKABrand.name) \(JIKABrand.version) (build \(JIKABrand.build))",
                      "OS: \(platform) \(ProcessInfo.processInfo.operatingSystemVersionString)",
                      "Exported: \(Self.timestamp(date, in: timeZone, fractionalSeconds: false))", ""]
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
