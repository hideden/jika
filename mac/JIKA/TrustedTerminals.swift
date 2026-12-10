import Darwin
import Foundation

/// JIKA terminals on this Mac whose `jika send`, `open` and `browser` run without asking.
///
/// A command belongs to a terminal when the kernel's parent chain of the `jika` process reaches that
/// terminal's jika-shell helper. Another process can't place itself under that helper, and there's no
/// secret for it to copy out of an environment or a log. A process that leaves the chain, such as a tmux
/// server or a job left running after its shell exited, asks each time.
@MainActor
final class TrustedTerminals: ObservableObject {
    static let shared = TrustedTerminals()

    struct Entry: Identifiable {
        let id: UUID
        /// The terminal's jika-shell helper.
        let processID: pid_t
        let approvedAt = Date()
        weak var terminal: LocalTerminalSession?
    }

    @Published private(set) var entries: [Entry] = []
    /// Live terminals, in the order they opened.
    var terminals: [Entry] { entries.filter { $0.terminal != nil } }

    func add(_ terminal: LocalTerminalSession, processID: pid_t) {
        entries.removeAll { $0.id == terminal.id || $0.terminal == nil }
        entries.append(Entry(id: terminal.id, processID: processID, terminal: terminal))
    }

    /// The terminal closed, or its approval was revoked. Its commands ask each time from now on.
    func remove(_ id: UUID) {
        entries.removeAll { $0.id == id || $0.terminal == nil }
    }

    func isTrusted(_ id: UUID) -> Bool {
        terminals.contains { $0.id == id }
    }

    /// The approved terminal that started `pid`, if any.
    func terminal(running pid: pid_t, parent: (pid_t) -> pid_t? = TrustedTerminals.parent(of:)) -> UUID? {
        let helpers = Dictionary(terminals.map { ($0.processID, $0.id) }, uniquingKeysWith: { first, _ in first })
        var current = pid
        // A real chain is a few processes deep. The bound guards against a loop from reused IDs.
        for _ in 0..<64 {
            guard let next = parent(current), next > 1, next != current else { return nil }
            if let id = helpers[next] { return id }
            current = next
        }
        return nil
    }

    nonisolated static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
