import Combine
import Foundation

/// A viewer opens one attachment per visible shell. The host echoes its unique ID on
/// every stream frame, including output acknowledgements, grid changes and closure.
@MainActor
final class RemoteTerminalAttachment: ObservableObject {
    private struct SizeControl: Equatable {
        let canResize: Bool
        let shared: Bool
    }

    let display = TerminalDisplay()
    @Published private(set) var tabID: UUID?
    @Published var state: TerminalState = .idle
    @Published private(set) var appearance: TerminalAppearance?
    @Published private var sizeControl: SizeControl?
    private(set) var id: UUID?
    private(set) var displayTimeoutID: UUID?
    private(set) var outputSuspended = false
    private var resumingDisplayID: UUID?
    private var usesOutputFlow = false
    private var grid = (columns: 80, rows: 24)
    private var stableGrid: (columns: Int, rows: Int)?
    private var acknowledgedGrid: (columns: Int, rows: Int)?
    private var lastSharedViewport: (columns: Int, rows: Int)?
    private var pendingResize: Task<Void, Never>?
    private var openTimeout: Task<Void, Never>?
    private weak var session: SessionModel?
    private let send: (TerminalFrame) -> Void

    init(session: SessionModel, send: @escaping (TerminalFrame) -> Void) {
        self.session = session
        self.send = send
    }

    var canFitToThisDevice: Bool {
        guard state == .active, session?.remoteTerminalInputAllowed == true, let sizeControl else { return false }
        return sizeControl.shared || !sizeControl.canResize
    }

    func open(_ tabID: UUID) {
        guard self.tabID != tabID || id == nil else { return }
        detach()
        self.tabID = tabID
        beginDisplay(for: tabID)
    }

    // A suspended display keeps its shell and grid. The old ID remains valid for
    // close/revocation, but input is disabled until the Mac confirms the new ID.
    func suspendOutput() {
        guard usesOutputFlow, state == .active, let id, session?.supportsDisplayResume == true else { return }
        pendingResize?.cancel()
        display.cancelImagePaste()
        display.onOutputConsumed = nil
        outputSuspended = true
        state = .opening
        GuestDiagnostics.record("viewer.terminal.suspend-request")
        send(.suspendOutput(id: id))
    }

    func resumeOutput() {
        guard outputSuspended, let id, let tabID else { return }
        outputSuspended = false
        usesOutputFlow = false
        resumingDisplayID = id
        beginDisplay(for: tabID, resuming: id)
    }

    private func beginDisplay(for tabID: UUID, resuming previous: UUID? = nil) {
        let id = UUID()
        self.id = id
        state = .opening
        if let previous {
            GuestDiagnostics.record("viewer.terminal.resume-request")
            send(.resumeOutput(id: previous, newID: id))
        } else {
            display.reset()
            display.setGrid(columns: grid.columns, rows: grid.rows)
            send(.openTab(id: id, tabID: tabID, columns: grid.columns, rows: grid.rows,
                          supportsSharedSize: true, supportsOutputFlow: true))
        }
        openTimeout = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(12))
                // WebKit may report route loss just after we sent resumeOutput.
                // Its ordered queue gets one ICE recovery window plus the final probe.
                if previous != nil, self?.session?.transport.isRecoveringRoute == true {
                    try await Task.sleep(for: .seconds(35))
                }
            } catch { return }
            guard let self, self.id == id, state == .opening else { return }
            detach()
            state = .closed(L("terminal.mac.response.timeout"))
        }
    }

    func detach(sendClose: Bool = true) {
        openTimeout?.cancel()
        openTimeout = nil
        if let id, sendClose { send(.close(id: id)) }
        id = nil
        displayTimeoutID = nil
        outputSuspended = false
        resumingDisplayID = nil
        if appearance != nil { appearance = nil }
        usesOutputFlow = false
        display.onOutputConsumed = nil
        if sizeControl != nil { sizeControl = nil }
        acknowledgedGrid = nil
        pendingResize?.cancel()
        pendingResize = nil
        lastSharedViewport = nil
    }

    func clear(sendClose: Bool) {
        detach(sendClose: sendClose)
        tabID = nil
        state = .idle
        stableGrid = nil
        display.reset()
    }

    @discardableResult
    func receive(_ frame: TerminalFrame) -> Bool {
        guard let id else { return false }
        switch frame {
        case .opened(id) where state == .opening && !outputSuspended && resumingDisplayID == nil:
            GuestDiagnostics.record("viewer.terminal.opened")
            openTimeout?.cancel()
            state = .active
        case let .appearance(candidate, profile) where candidate == id && session?.remoteTerminalAllowed == true:
            if appearance != profile { appearance = profile }
        case .outputFlow(id, let preservesDisplay) where state == .opening && !usesOutputFlow:
            if resumingDisplayID != nil {
                resumingDisplayID = nil
                // The host sends the current grid before the snapshot. An idle
                // terminal can keep its entire scrollback and scroll position.
                if preservesDisplay == true {
                    GuestDiagnostics.record("viewer.terminal.display-reused")
                } else {
                    GuestDiagnostics.record("viewer.terminal.display-refresh")
                    display.reset()
                    renderGrid()
                }
            }
            usesOutputFlow = true
            display.onOutputConsumed = { [weak self] count in
                guard let self, self.id == id, usesOutputFlow else { return }
                send(.outputConsumed(id: id, bytes: count))
            }
        case let .output(candidate, bytes) where candidate == id && state == .active:
            display.append(bytes)
        case let .grid(candidate, columns, rows) where candidate == id:
            acknowledgedGrid = (columns, rows)
            renderGrid()
        case let .sizeControl(candidate, canResize, shared) where candidate == id:
            let size = SizeControl(canResize: canResize, shared: shared)
            if sizeControl != size {
                sizeControl = size
                pendingResize?.cancel()
                pendingResize = nil
                lastSharedViewport = canResize && shared ? display.measuredStableGrid ?? stableGrid : nil
                renderGrid()
            }
        // The original display can time out before a late suspend request reaches
        // the host. Accept its queued end only until the replacement is confirmed.
        case let .ended(candidate, reason) where candidate == id || candidate == resumingDisplayID:
            detach(sendClose: false)
            if reason == TerminalFrame.displayTimeout {
                GuestDiagnostics.record("viewer.terminal.display-timeout")
                displayTimeoutID = candidate
            }
            state = .closed(TerminalFrame.localizedEndReason(reason))
        default:
            return false
        }
        return true
    }

    func resize(columns: Int, rows: Int, stableColumns: Int? = nil, stableRows: Int? = nil) {
        guard (1...500).contains(columns), (1...300).contains(rows) else { return }
        let stable = (columns: stableColumns ?? columns, rows: stableRows ?? rows)
        guard (1...500).contains(stable.columns), (1...300).contains(stable.rows) else { return }
        let stableChanged = stableGrid.map { $0 != stable } ?? false
        grid = (columns, rows)
        stableGrid = stable
        guard state == .active, session?.remoteTerminalInputAllowed == true, let id else { return }
        if let sizeControl {
            guard sizeControl.canResize else { return }
            if sizeControl.shared {
                if stableChanged || lastSharedViewport == nil { scheduleSharedResize(stable, id: id) }
                return
            }
        }
        send(.resize(id: id, columns: columns, rows: rows))
    }

    func fitToThisDevice() {
        guard canFitToThisDevice, let id else { return }
        let size = display.measuredStableGrid ?? stableGrid ?? grid
        send(.takeSizeControl(id: id, columns: size.columns, rows: size.rows))
    }

    private func scheduleSharedResize(_ viewport: (columns: Int, rows: Int), id: UUID) {
        pendingResize?.cancel()
        pendingResize = nil
        guard let lastSharedViewport else {
            self.lastSharedViewport = viewport
            return
        }
        guard viewport != lastSharedViewport else { return }
        pendingResize = Task { [weak self] in
            // Ignore intermediate geometry while the keyboard or window is animating.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, self.id == id, session?.remoteTerminalInputAllowed == true,
                  sizeControl == SizeControl(canResize: true, shared: true),
                  stableGrid.map({ $0 == viewport }) == true else { return }
            pendingResize = nil
            self.lastSharedViewport = viewport
            send(.resize(id: id, columns: viewport.columns, rows: viewport.rows))
        }
    }

    private func renderGrid() {
        guard resumingDisplayID == nil, let grid = acknowledgedGrid else { return }
        let shared = sizeControl.map { $0.shared || !$0.canResize } ?? false
        display.setGrid(columns: grid.columns, rows: grid.rows, sharedViewport: shared)
    }
}
