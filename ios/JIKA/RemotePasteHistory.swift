import Combine
import Foundation

@MainActor
final class RemotePasteHistory: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let text: String

        var preview: String {
            let prefix = text.prefix(24)
            let line = String(prefix.map { $0.isWhitespace ? Character(" ") : $0 })
            return prefix.endIndex == text.endIndex ? line : line + "…"
        }
    }

    static let shared = RemotePasteHistory(fileURL: URL.applicationSupportDirectory
        .appending(path: "PasteHistory/entries.plist"))
    static let enabledKey = "paste.history.enabled"
    /// Larger pastes are still sent. They are only left out of the history.
    static let maximumEntryBytes = 64 * 1024
    private static let storage = DispatchQueue(label: "JIKA.PasteHistory.storage", qos: .utility)
    private let fileURL: URL
    private let preferences: UserDefaults
    @Published private(set) var entries: [Entry]
    @Published private(set) var isRecordingEnabled: Bool

    init(fileURL: URL, preferences: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.preferences = preferences
        isRecordingEnabled = preferences.object(forKey: Self.enabledKey) as? Bool ?? true
        entries = Self.storage.sync {
            guard let data = try? Data(contentsOf: fileURL),
                  let saved = try? PropertyListDecoder().decode([Entry].self, from: data) else { return [] }
            return Array(saved.prefix(20))
        }
    }

    /// Turning the history off also deletes what was saved. If that fails, the setting stays on.
    func setRecordingEnabled(_ enabled: Bool) throws {
        if !enabled { try clear() }
        preferences.set(enabled, forKey: Self.enabledKey)
        isRecordingEnabled = enabled
    }

    func clear() throws {
        // Finish queued writes before deleting so an older snapshot cannot restore the history.
        try Self.storage.sync {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
                // History may not have been written yet.
            }
        }
        entries.removeAll()
    }

    func remove(_ id: Entry.ID) throws {
        let remaining = entries.filter { $0.id != id }
        guard remaining.count != entries.count else { return }
        guard !remaining.isEmpty else { return try clear() }
        // Wait for the file, as clear() does, so a failed write cannot bring the entry back on the next launch.
        try Self.storage.sync { [fileURL] in try Self.write(remaining, to: fileURL) }
        entries = remaining
    }

    func record(_ text: String) {
        guard isRecordingEnabled, !text.isEmpty, text.utf8.count <= Self.maximumEntryBytes else { return }
        // Terminals can distinguish byte sequences that look identical on screen.
        let match = entries.firstIndex { $0.text.utf8.elementsEqual(text.utf8) }
        if match == 0 { return }
        var recent = entries
        let entry = match.map { recent.remove(at: $0) } ?? Entry(id: UUID(), text: text)
        recent.insert(entry, at: 0)
        let updated = Array(recent.prefix(20))
        entries = updated
        Self.storage.async { [fileURL] in
            do {
                try Self.write(updated, to: fileURL)
            } catch {
                DebugLogStore.shared.record("paste.history.save-failed")
            }
        }
    }

    @discardableResult
    func send(_ text: String, recording: Bool, using action: (String) -> Bool) -> Bool {
        guard !text.isEmpty, action(text) else { return false }
        if recording { record(text) }
        return true
    }

    private nonisolated static func write(_ entries: [Entry], to fileURL: URL) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try PropertyListEncoder().encode(entries)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
