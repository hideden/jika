import Foundation
import SwiftUI

@MainActor
final class LocalTerminalSession: ObservableObject, Identifiable {
    // All workspaces, including guest workspaces, share this process-lifetime sequence.
    private static var nextNumber = 1
    let id = UUID()
    let number: Int
    let directory: URL
    let display = TerminalDisplay(isHost: true)
    @Published private(set) var title: String
    @Published private(set) var state = TerminalState.idle {
        didSet {
            guard oldValue != state else { return }
            display.setHostRunning(state == .active)
            onStateChange?(state)
        }
    }

    // The peer may hold output while it captures the initial screen. Otherwise
    // each chunk is rendered locally even when a peer is attached.
    var holdOutputIfNeeded: ((Data) -> Bool)?
    var onStateChange: ((TerminalState) -> Void)?
    var onTitleChange: (() -> Void)?
    var onLocalGridChange: (() -> Void)?
    var onShellExit: (() -> Void)?

    private let host = ShellHost()
    private(set) var localGrid = (columns: 80, rows: 24)
    private var usesSharedGrid = false

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        number = Self.nextNumber
        Self.nextNumber += 1
        self.directory = directory
        title = TerminalTabInfo(id: id, number: number, title: ShellHost.defaultTitle()).title
        host.onOutput = { [weak self] bytes in
            guard let self, self.holdOutputIfNeeded?(bytes) != true else { return }
            self.display.append(bytes)
        }
        host.onTitle = { [weak self] title in
            guard let self, self.state == .active else { return }
            self.updateTitle(title)
        }
        host.onExit = { [weak self] reason, cause in
            self?.finish(reason: reason, shellExited: cause == .shellExit)
        }
        display.onInput = { [weak self] bytes in self?.sendInput(bytes) }
        display.onResize = { [weak self] columns, rows in self?.resize(columns: columns, rows: rows) }
        display.onFailure = { [weak self] in self?.finish(reason: L("Mac のターミナル画面を表示できませんでした。")) }
    }

    func start(environment: [String: String]? = nil) {
        guard state != .active else { return }
        updateTitle(ShellHost.defaultTitle(environment: environment))
        display.reset()
        do {
            try host.launch(in: directory, environment: environment)
            try host.open(columns: localGrid.columns, rows: localGrid.rows)
            state = .active
        } catch { finish(reason: error.localizedDescription) }
    }

    func sendInput(_ bytes: Data) {
        guard state == .active else { return }
        do { try host.write(bytes) }
        catch { finish(reason: error.localizedDescription) }
    }

    func resize(columns: Int, rows: Int) {
        guard (1...500).contains(columns), (1...300).contains(rows) else { return }
        let changed = localGrid != (columns, rows)
        localGrid = (columns, rows)
        guard state == .active, !usesSharedGrid else { return }
        if changed { onLocalGridChange?() }
        do { try host.resize(columns: columns, rows: rows) }
        catch { finish(reason: error.localizedDescription) }
    }

    func close() {
        if case .closed = state { return }
        finish(reason: L("Mac のシェルを終了しました。"))
    }

    func resizeForPeer(columns: Int, rows: Int) -> Bool {
        guard state == .active else { return false }
        do {
            try host.resize(columns: columns, rows: rows)
            usesSharedGrid = true
            display.setGrid(columns: columns, rows: rows)
            return state == .active
        } catch {
            finish(reason: error.localizedDescription)
            return false
        }
    }

    func restoreLocalGrid() {
        guard usesSharedGrid else { return }
        usesSharedGrid = false
        display.releaseGrid()
        resize(columns: localGrid.columns, rows: localGrid.rows)
    }

    private func finish(reason: String, shellExited: Bool = false) {
        host.stop()
        state = .closed(reason)
        restoreLocalGrid()
        if shellExited, case .closed = state { onShellExit?() }
    }

    private func updateTitle(_ name: String) {
        let title = TerminalTabInfo(id: id, number: number, title: name).title
        guard self.title != title else { return }
        self.title = title
        onTitleChange?()
    }
}
