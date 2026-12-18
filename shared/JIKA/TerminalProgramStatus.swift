import SwiftUI

/// Only the fixed state and host timestamp accompany the process name in
/// the tab catalog. OSC text stays out of both the catalog and APNs.
enum TerminalProgramStatus: String, Codable, CaseIterable {
    case idle, working, waiting, permission, question, auth, done, error

    var requiresAttention: Bool { self != .idle && self != .working }

    var showsElapsedTime: Bool {
        switch self {
        case .working, .waiting, .permission, .question, .auth: true
        case .idle, .done, .error: false
        }
    }

    var label: String {
        switch self {
        case .idle: L("terminal.status.idle")
        case .working: L("terminal.status.working")
        case .waiting: L("terminal.status.waiting")
        case .permission: L("terminal.status.permission")
        case .question: L("terminal.status.question")
        case .auth: L("terminal.status.auth")
        case .done: L("terminal.status.done")
        case .error: L("terminal.status.error")
        }
    }

    var color: Color {
        switch self {
        case .idle: JIKAStyle.muted
        case .working: .orange
        case .waiting, .permission, .question, .auth: .blue
        case .done: JIKAStyle.brandGreen
        case .error: .red
        }
    }

    var symbol: String {
        switch self {
        case .idle: "circle"
        case .working: "ellipsis.circle.fill"
        case .waiting: "pause.circle.fill"
        case .permission: "hand.raised.fill"
        case .question: "questionmark.circle.fill"
        case .auth: "lock.fill"
        case .done: "checkmark.circle.fill"
        case .error: "exclamationmark.circle.fill"
        }
    }

    func accessibleLabel(viewed: Bool) -> String {
        self == .done && viewed ? L("terminal.status.done.viewed") : label
    }

    func elapsedAccessibilityValue(startedAt: TimeInterval?) -> Text {
        guard showsElapsedTime, let startedAt else { return Text(verbatim: "") }
        return Text(min(.now, Date(timeIntervalSince1970: startedAt)), style: .timer)
    }
}

/// Only the status label ticks. Its next refresh coincides with the next
/// displayed unit, including when the tab is opened midway through a minute.
struct TerminalStatusClock: TimelineSchedule {
    static let dimAfter = 100 * 60
    let startedAt: TimeInterval
    var showsElapsed = true

    private var start: Date { Date(timeIntervalSince1970: startedAt) }
    private var dimDate: Date { start.addingTimeInterval(Double(Self.dimAfter)) }

    private func seconds(at date: Date) -> Int {
        Int(max(0, date.timeIntervalSince(start)))
    }

    func isDimmed(at date: Date) -> Bool {
        date >= dimDate
    }

    func entries(from startDate: Date, mode: Mode) -> some Sequence<Date> {
        sequence(first: startDate) { date -> Date? in
            // SwiftUI can discard the final entry of a finite schedule.
            // Keep the dimmed checkmark valid indefinitely after its one tick.
            if !showsElapsed {
                if date < dimDate { return dimDate }
                return date < .distantFuture ? .distantFuture : nil
            }
            let elapsed = seconds(at: date)
            let unit: Int
            if elapsed >= 86_400 { unit = 3_600 }
            else if elapsed >= 60 || mode == .lowFrequency { unit = 60 }
            else { unit = 1 }
            let next = start.addingTimeInterval(Double((elapsed / unit + 1) * unit))
            // A fractional timestamp must never schedule the same tick twice.
            return next > date ? next : date.addingTimeInterval(1)
        }
    }

    func label(at date: Date, compact: Bool = false, locale: Locale = .autoupdatingCurrent) -> String {
        let elapsed = seconds(at: date)
        let units: Set<Duration.UnitsFormatStyle.Unit>
        if elapsed < 60 { units = [.seconds] }
        else if elapsed < Self.dimAfter || (compact && elapsed < 86_400) { units = [.minutes] }
        else if elapsed < 86_400 { units = [.hours, .minutes] }
        else { units = compact ? [.hours] : [.days, .hours] }
        return Duration.seconds(elapsed).formatted(
            .units(allowed: units, width: .narrow, fractionalPart: .hide(rounded: .down)).locale(locale)
        )
    }
}

/// A completion belongs to a particular turn. The optional timestamp also
/// lets a new turn be distinguished across coalesced catalog updates.
struct TerminalCompletion: Hashable {
    let tabID: UUID
    let startedAt: TimeInterval?
}

extension TerminalTabInfo {
    var completion: TerminalCompletion? {
        status == .done ? TerminalCompletion(tabID: id, startedAt: statusStartedAt) : nil
    }

    var elapsedAccessibilityValue: Text {
        status?.elapsedAccessibilityValue(startedAt: statusStartedAt) ?? Text(verbatim: "")
    }
}

/// Session-local presentation state. Reading a result never sends a frame,
/// changes the host's program state or acknowledges a different viewer's tab.
@MainActor @Observable
final class ViewedTerminalCompletions {
    private var viewed: Set<TerminalCompletion> = []

    func contains(_ tab: TerminalTabInfo) -> Bool {
        guard let completion = tab.completion else { return false }
        return viewed.contains(completion)
    }

    func markViewed(_ completion: TerminalCompletion) {
        viewed.insert(completion)
    }

    func reconcile(with tabs: [TerminalTabInfo]) {
        guard !viewed.isEmpty else { return }
        viewed.formIntersection(tabs.compactMap(\.completion))
    }
}

/// Keep one clock per visible line. All width alternatives share the same
/// tick, and a time update never invalidates the terminal or its scroll view.
struct TerminalStatusLine<Content: View>: View {
    let status: TerminalProgramStatus
    let startedAt: TimeInterval?
    let viewed: Bool
    var tint: Color?
    @ViewBuilder let content: (TerminalStatusBadge) -> Content
    @Environment(\.locale) private var locale

    var body: some View {
        if let startedAt, status.showsElapsedTime || (status == .done && !viewed) {
            let clock = TerminalStatusClock(startedAt: startedAt, showsElapsed: status.showsElapsedTime)
            TimelineView(clock) { tick in
                let dimmed = clock.isDimmed(at: tick.date)
                let elapsed = clock.showsElapsed ? clock.label(at: tick.date, locale: locale) : nil
                let short = dimmed && clock.showsElapsed ? clock.label(at: tick.date, compact: true, locale: locale) : elapsed
                content(TerminalStatusBadge(status: status, viewed: viewed, tint: tint, dimmed: dimmed,
                                            elapsed: elapsed, short: short))
            }
            .id(startedAt)
        } else {
            content(TerminalStatusBadge(status: status, viewed: viewed, tint: tint))
        }
    }
}

struct TerminalStatusBadge {
    enum Style { case full, compact, compactText, statusOnly, textOnly, symbolOnly }

    let status: TerminalProgramStatus
    let viewed: Bool
    let tint: Color?
    var dimmed = false
    var elapsed: String?
    var short: String?

    private var color: Color {
        if (status == .done && viewed) || (dimmed && (status == .working || status == .done)) {
            return JIKAStyle.muted
        }
        return tint ?? status.color
    }

    func label(_ style: Style = .full) -> some View {
        let time: String? = switch style {
        case .full: elapsed
        case .compact, .compactText: short
        case .statusOnly, .textOnly, .symbolOnly: nil
        }
        let description = [status.accessibleLabel(viewed: viewed), elapsed].compactMap { $0 }.joined(separator: ", ")
        return HStack(spacing: 3) {
            if style != .textOnly && style != .compactText { Image(systemName: status.symbol) }
            if style != .symbolOnly { Text(verbatim: status.label) }
            if let time {
                Text(verbatim: time).monospacedDigit()
                    .foregroundStyle(dimmed ? JIKAStyle.muted : color)
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: description))
        .help(Text(verbatim: description))
    }

    // Preserve a readable program name on narrow cards and sidebars. Drop
    // the extra unit, then the symbol, before dropping the program name.
    func withProgram(_ program: String?, font: Font, spread: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            if let program {
                pair(program, font: font, spread: spread, style: .full)
                if short != elapsed { pair(program, font: font, spread: spread, style: .compact) }
                if elapsed != nil { pair(program, font: font, spread: spread, style: .compactText) }
            }
            if short != elapsed { label().fixedSize() }
            label(.compact).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: spread ? .trailing : .leading)
    }

    private func pair(_ program: String, font: Font, spread: Bool, style: Style) -> some View {
        HStack(spacing: spread ? 2 : 5) {
            Text(verbatim: program).font(font).foregroundStyle(JIKAStyle.muted).fixedSize()
            if spread { Spacer(minLength: 0) }
            label(style).fixedSize()
        }
    }
}
