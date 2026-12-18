import SwiftUI

extension TerminalProgramStatus {
    /// A completed job can issue a notification, but needs no response.
    var tabActionPriority: Int? {
        switch self {
        case .permission: 0
        case .question: 1
        case .auth: 2
        case .waiting: 3
        case .error: 4
        case .idle, .working, .done: nil
        }
    }

    var tabTint: Color {
        switch self {
        case .permission, .question, .auth, .waiting: Color(red: 0.48, green: 0.75, blue: 1)
        case .error: Color(red: 1, green: 0.55, blue: 0.54)
        default: color
        }
    }
}

struct PhoneTerminalTabItem: Identifiable, Equatable {
    let tab: TerminalTabInfo
    let details: TerminalTabDetails?
    var alias: String?
    var completionViewed = false

    var id: UUID { tab.id }
    var name: String { alias ?? details?.title ?? details?.folderName ?? tab.title }
    var program: String? { name == tab.title ? nil : tab.title }
    var label: String {
        [L(.terminalTabNumberTitle(tab.number, name)), details?.directory, program,
         tab.status?.accessibleLabel(viewed: completionViewed)]
            .compactMap { $0 }.joined(separator: ", ")
    }

    func statusLine<Content: View>(_ status: TerminalProgramStatus,
                                   @ViewBuilder content: @escaping (TerminalStatusBadge) -> Content) -> some View {
        TerminalStatusLine(status: status, startedAt: tab.statusStartedAt, viewed: completionViewed,
                           tint: status.tabTint, content: content)
    }
}

struct PhoneTerminalTabWindow: Equatable {
    enum Direction { case left, right }
    struct Shortcut: Equatable {
        let tab: TerminalTabInfo
        /// A return shortcut does not present a stale status as a fresh request.
        let direction: Direction?
    }

    let start: Int
    let visible: Set<UUID>
    let offscreenCount: Int
    let shortcut: Shortcut?

    // Reserve room for a possible shortcut when deciding how many slots fit.
    // Showing or hiding it then changes only the widths, never the visible IDs.
    static func capacity(width: CGFloat, minimum: CGFloat, shortcut: CGFloat, count: Int) -> Int {
        let slots = Int(max(0, width - shortcut) / max(1, minimum))
        return max(1, min(count, slots))
    }

    static func ordered(_ tabs: [TerminalTabInfo]) -> [TerminalTabInfo] {
        // Swift's stable sort keeps the Mac's order within each status group.
        tabs.sorted { ($0.status?.tabActionPriority ?? .max) < ($1.status?.tabActionPriority ?? .max) }
    }

    init(tabs: [TerminalTabInfo], first: UUID?, capacity: Int, returnTo: UUID?) {
        let lower = min(tabs.firstIndex { $0.id == first } ?? 0, max(0, tabs.count - capacity))
        let upper = min(tabs.count, lower + capacity)
        start = lower
        visible = Set(tabs[lower..<upper].map(\.id))
        var count = 0
        var next: Shortcut?
        var best = Int.max
        for (index, tab) in tabs.enumerated() where !(lower..<upper).contains(index) {
            guard let priority = tab.status?.tabActionPriority else { continue }
            count += 1
            if priority < best {
                best = priority
                next = Shortcut(tab: tab, direction: index < lower ? .left : .right)
            }
        }
        offscreenCount = count
        if let next {
            shortcut = next
        } else if let returnTo, !visible.contains(returnTo), let tab = tabs.first(where: { $0.id == returnTo }) {
            shortcut = Shortcut(tab: tab, direction: nil)
        } else {
            shortcut = nil
        }
    }

    func leadingTab(revealing selection: UUID?, in tabs: [TerminalTabInfo]) -> UUID? {
        guard !tabs.isEmpty else { return nil }
        guard let index = tabs.firstIndex(where: { $0.id == selection }),
              !visible.contains(tabs[index].id) else { return tabs[start].id }
        let first = min(max(0, index - visible.count / 2), tabs.count - visible.count)
        return tabs[first].id
    }
}

/// Shared by the strip and its overlay. The model remains the only owner of
/// the selected shell, including split focus, terminal swipes and reconnects.
@MainActor @Observable
final class PhoneTerminalTabNavigation {
    static let aliasLength = 30

    struct Notice: Hashable {
        let id: UUID
        let status: TerminalProgramStatus
    }

    var firstID: UUID?
    var showsList = false
    var notice: Notice?
    private(set) var returnTo: UUID?
    private var destination: UUID?
    private var aliases: [UUID: String] = [:]

    func item(_ tab: TerminalTabInfo, in model: SessionModel) -> PhoneTerminalTabItem {
        PhoneTerminalTabItem(tab: tab, details: model.remoteTerminalTabDetails[tab.id], alias: aliases[tab.id],
                             completionViewed: model.viewedTerminalCompletions.contains(tab))
    }

    func rename(_ id: UUID, to value: String) {
        aliases[id] = TerminalTabDetails.displayText(String(value.prefix(Self.aliasLength)))
    }

    func open(_ tab: TerminalTabInfo, from previous: UUID?, select: (UUID) -> Void) {
        dismiss()
        guard tab.id != previous else {
            // The active shell can be outside the strip after a manual scroll.
            firstID = tab.id
            return
        }
        if tab.id == returnTo || tab.status?.tabActionPriority == nil {
            returnTo = nil
        } else if returnTo == nil {
            returnTo = previous
        }
        destination = tab.id
        select(tab.id)
    }

    func selectionChanged(_ id: UUID?) {
        if id == nil || id != destination { returnTo = nil }
        destination = nil
        dismiss()
    }

    func dismiss() {
        notice = nil
        showsList = false
    }

    func clear() {
        dismiss()
        firstID = nil
        destination = nil
        returnTo = nil
        aliases.removeAll()
    }

    func showList() {
        notice = nil
        showsList = true
    }

    func catalogChanged(from old: [TerminalTabInfo], to tabs: [TerminalTabInfo],
                        window: PhoneTerminalTabWindow, selected: UUID?) {
        guard !tabs.isEmpty else { return clear() }
        let ids = Set(tabs.map(\.id))
        if let returnTo, !ids.contains(returnTo) { self.returnTo = nil }
        aliases = aliases.filter { ids.contains($0.key) }
        if let notice, !tabs.contains(where: { $0.id == notice.id && $0.status == notice.status }) {
            self.notice = nil
        }
        guard !old.isEmpty, !showsList else { return }
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        let incoming = tabs.filter {
            $0.id != selected && !window.visible.contains($0.id) && $0.status?.tabActionPriority != nil &&
                previous[$0.id]?.status != $0.status
        }
        if let tab = PhoneTerminalTabWindow.ordered(incoming).first, let status = tab.status {
            notice = Notice(id: tab.id, status: status)
        }
    }
}
