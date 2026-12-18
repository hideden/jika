import Foundation

/// Per-PTY records for the Program Status Protocol. xterm owns the escape
/// parser, including chunk boundaries, BEL/ST termination and cancellation.
struct TerminalProgramReports {
    private struct Record {
        let id: String
        let status: TerminalProgramStatus
        let app: String?
        let title: String?

        var priority: Int {
            switch status {
            case .waiting, .permission, .question, .auth: 5
            case .error: 4
            case .done: 3
            case .working: 2
            case .idle: 1
            }
        }
    }

    private var records: [Record] = [] // most recent last, at most 256 entries
    private var current: Record? { records.reversed().max { $0.priority < $1.priority } }
    var status: TerminalProgramStatus? { current?.status }

    /// Local presentation only. Never use this text as the process name.
    var title: String? { inherited(\.title) }
    var app: String? { inherited(\.app) }

    private func inherited(_ key: KeyPath<Record, String?>) -> String? {
        guard let current else { return nil }
        let nearest = records.lazy.filter { $0[keyPath: key] != nil && Self.contains($0.id, current.id) }
            .max { $0.id.utf8.count < $1.id.utf8.count }
        return nearest?[keyPath: key]
    }

    func tabTitle(process: String) -> String {
        // The native Claude launcher may resolve to a binary named "2.1.348".
        // Preserve ordinary process names and never trust OSC text as a label.
        let wrapper = process == "node" || process == "bun"
        if wrapper, app == "codex" { return "codex" }
        guard app == "claude-code" else { return process }
        let parts = process.split(separator: ".", omittingEmptySubsequences: false)
        let version = parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
        return wrapper || version ? "claude" : process
    }

    private static func contains(_ parent: String, _ id: String) -> Bool {
        parent.isEmpty || id == parent || id.hasPrefix(parent + "/")
    }

    mutating func prompt() {
        records.removeAll { $0.status != .done && $0.status != .error }
    }

    mutating func acknowledge() {
        records.removeAll { $0.status == .done || $0.status == .error }
    }

    /// Report only new attention events. Changing progress or replaying an
    /// existing record must not ring again, even for a non-primary task.
    @discardableResult
    mutating func receive(_ body: String) -> TerminalProgramStatus? {
        guard let fields = Self.fields(body), let state = fields["state"] else { return nil }
        let id = fields["id"] ?? ""
        if fields["id"] != nil {
            let parts = id.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count <= 8, parts.allSatisfy(Self.validName) else { return nil }
        }
        let status: TerminalProgramStatus
        switch state {
        case "clear":
            records.removeAll { Self.contains(id, $0.id) }
            return nil
        case "idle": status = .idle
        case "working": status = .working
        case "done": status = .done
        case "error": status = .error
        case "blocked":
            switch fields["kind"] {
            case "permission": status = .permission
            case "question": status = .question
            case "auth": status = .auth
            default: status = .waiting
            }
        default: return nil
        }
        let previous = records.firstIndex { $0.id == id }.map { records.remove(at: $0).status }
        if records.count == 256 { records.removeFirst() }
        let app = fields["app"].flatMap { Self.validName($0[...]) ? $0 : nil }
        records.append(Record(id: id, status: status, app: app, title: fields["title"]))
        guard previous != status else { return nil }
        // Child completions are common during an agent turn. Only the root
        // indicates the user-facing turn has ended. Any task can need input.
        switch status {
        case .done, .error: return id.isEmpty ? status : nil
        case .waiting, .permission, .auth, .question: return status
        default: return nil
        }
    }

    private static func validName(_ text: Substring) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) ||
                [43, 45, 46, 95].contains($0)
        }
    }

    private static func fields(_ body: String) -> [String: String]? {
        // ESC ] 7501 ; … ESC \ (use the longer terminator for either form).
        guard body.utf8.count <= 4087 else { return nil }
        var result = [String: String]()
        for pair in body.split(separator: ":") {
            guard let equal = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<equal].trimmingCharacters(in: .whitespaces)
            let value = pair[pair.index(after: equal)...].trimmingCharacters(in: .whitespaces)
            guard key.utf8.count <= 16 else { return nil }
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) }) else { continue }
            let validValue = value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (43...57).contains($0) || $0 == 61 || $0 == 95 }
            // A malformed id must never fall back to the root, in particular
            // for a clear report, which would otherwise remove every record.
            guard validValue else {
                if key == "id" { return nil }
                continue
            }
            switch key {
            case "id": guard value.utf8.count <= 128 else { return nil }
            case "app": guard value.utf8.count <= 32 else { return nil }
            case "msg", "title":
                let limit = key == "msg" ? 2048 : 192
                guard value.utf8.count <= (limit + 2) / 3 * 4 else { return nil }
                let padded = value + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
                guard !value.contains("=") || padded == value,
                      let data = Data(base64Encoded: padded), data.count <= limit,
                      data.base64EncodedString() == padded,
                      let text = String(data: data, encoding: .utf8),
                      !text.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) })
                else { return nil }
                if key == "title" { result[key] = text }
                continue
            case "state", "kind": break
            default: continue
            }
            result[key] = value
        }
        return result
    }
}
