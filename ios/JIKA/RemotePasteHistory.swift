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
    private static let storage = DispatchQueue(label: "JIKA.PasteHistory.storage", qos: .utility)
    private let fileURL: URL
    @Published private(set) var entries: [Entry]

    init(fileURL: URL) {
        self.fileURL = fileURL
        entries = Self.storage.sync {
            guard let data = try? Data(contentsOf: fileURL),
                  let saved = try? PropertyListDecoder().decode([Entry].self, from: data) else { return [] }
            return Array(saved.prefix(20))
        }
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

    func record(_ text: String) {
        guard !text.isEmpty else { return }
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
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let data = try PropertyListEncoder().encode(updated)
                try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
                var url = fileURL
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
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
}
