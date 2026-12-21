import Combine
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
    @Published private(set) var programStatus: TerminalProgramStatus? {
        didSet {
            // Track the effective state of this tab, independent of OSC progress,
            // title changes and which (if any) viewers are currently connected.
            guard oldValue != programStatus else { return }
            statusStartedAt = programStatus?.showsElapsedTime == true || programStatus == .done
                ? Date.now.timeIntervalSince1970 : nil
            completionViewed = false
        }
    }
    private(set) var statusStartedAt: TimeInterval?
    private(set) var completionViewed = false

    func markCompletionViewed(startedAt: TimeInterval) {
        guard programStatus == .done, statusStartedAt == startedAt, !completionViewed else { return }
        objectWillChange.send()
        completionViewed = true
    }

    // Belongs to the live PTY, so it follows a tab across windows and resets on close.
    @Published var notificationsEnabled = false {
        didSet {
            if !notificationsEnabled { onNotificationsDisabled?() }
        }
    }
    var onNotificationsDisabled: (() -> Void)?
    var canNotify: Bool { trusted != nil && state == .active }
    var automaticallyApprovesCommands: Bool { trusted?.isTrusted(id) == true }

    func revokeCommandApproval() {
        guard automaticallyApprovesCommands else { return }
        trusted?.remove(id)
        objectWillChange.send()
    }
    private var reports = TerminalProgramReports()
    var tabTitle: String { reports.tabTitle(process: title) }

    // The sidebar and opted-in terminal viewers can use single-line display
    // hints. Keep them out of tabTitle, close confirmations, the catalog and alerts.
    @Published private(set) var sidebarTitle: String?
    private var windowTitle: String?
    let shellActivity = PassthroughSubject<Void, Never>()
    var shellDirectory: String { host.shellDirectory ?? directory.path }

    static func displayTitle(_ value: String?) -> String? {
        TerminalTabDetails.displayText(value)
    }

    static func displayDirectory(_ directory: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return directory == home ? "~" : directory.hasPrefix(home + "/") ? "~" + directory.dropFirst(home.count) : directory
    }

    /// Query the login shell only while someone is watching. A directory
    /// change need not change the process name or the OSC progress state.
    var directoryChanges: AnyPublisher<String, Never> {
        shellActivity
            .throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true)
            .compactMap { [weak self] in self?.shellDirectory }
            .prepend(shellDirectory)
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var tabDetailChanges: AnyPublisher<TerminalTabDetails, Never> {
        $sidebarTitle.combineLatest(directoryChanges)
            .map { title, path in TerminalTabDetails(title: title, directory: Self.displayDirectory(path)) }
            .removeDuplicates()
            .throttle(for: .milliseconds(200), scheduler: DispatchQueue.main, latest: true)
            .eraseToAnyPublisher()
    }

    private func refreshSidebarTitle() {
        let next = Self.displayTitle(reports.title) ?? windowTitle
        if next != sidebarTitle { sidebarTitle = next }
    }

    var onProgramEvent: ((TerminalProgramStatus) -> Void)?
    @Published private(set) var state = TerminalState.idle {
        didSet {
            guard oldValue != state else { return }
            display.setHostRunning(state == .active)
            onStateChange?(state)
        }
    }

    enum RemoteUpdate {
        case ownership(canResize: Bool, shared: Bool)
        case grid(columns: Int, rows: Int)
        case opened(snapshot: Data)
        case output(Data)
        case failed(String)
    }

    private struct Grid: Equatable {
        let columns: Int
        let rows: Int

        var isValid: Bool { (1...500).contains(columns) && (1...300).contains(rows) }
        var update: RemoteUpdate { .grid(columns: columns, rows: rows) }
    }

    private struct Ownership: Equatable {
        let canResize: Bool
        let shared: Bool

        var update: RemoteUpdate { .ownership(canResize: canResize, shared: shared) }
    }

    private struct RemoteAttachment {
        let supportsSharedSize: Bool
        let receive: (RemoteUpdate) -> Void
        var writable: Bool
        var preferredGrid: Grid
        var ready = false
        var outputPaused = false
        var reportedOwnership: Ownership?
    }

    private struct Bootstrap {
        let id = UUID()
        let grid: Grid
        var tail: [RemoteUpdate] = []
        var bytes = 0
        var invalidated = false
    }

    var onStateChange: ((TerminalState) -> Void)?
    var onTitleChange: (() -> Void)?
    var onShellExit: (() -> Void)?

    private let host = ShellHost()
    /// Where this shell's jika commands are approved. A guest's shell has none, so its commands always ask.
    private let trusted: TrustedTerminals?
    // The helper reports the foreground process as the title. The login shell's own name means an idle prompt.
    private var shellTitle: String
    var isRunningCommand: Bool { state == .active && title != shellTitle }
    private(set) var localGrid = (columns: 80, rows: 24)
    private var terminalGrid = Grid(columns: 80, rows: 24)
    private var terminalPixels: CGSize?
    private var remoteAttachments: [UUID: RemoteAttachment] = [:]
    private var resizeOwner: UUID?
    private var remoteGridLocked = false
    private var bootstrap: Bootstrap?
    private var bootstrapTimeout: Task<Void, Never>?

    private var sharedViewport: Bool {
        remoteAttachments.count > 1 || (remoteGridLocked && resizeOwner == nil)
    }

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser, trusted: TrustedTerminals? = .shared) {
        number = Self.nextNumber
        Self.nextNumber += 1
        self.directory = directory
        self.trusted = trusted
        let shell = TerminalTabInfo(id: id, number: number, title: ShellHost.defaultTitle()).title
        title = shell
        shellTitle = shell
        host.onOutput = { [weak self] bytes in
            guard let self else { return }
            self.display.append(bytes)
            self.relay(.output(bytes), byteCount: bytes.count)
            self.shellActivity.send()
        }
        host.onTitle = { [weak self] title in
            guard let self, self.state == .active else { return }
            self.updateTitle(title)
        }
        host.onExit = { [weak self] reason, cause in
            self?.finish(reason: reason, shellExited: cause == .shellExit)
        }
        display.onInput = { [weak self] bytes in self?.sendInput(bytes) }
        display.onProgramReport = { [weak self] in self?.receiveProgramReport($0) }
        display.onWindowTitle = { [weak self] title in
            guard let self, self.state == .active else { return }
            self.windowTitle = Self.displayTitle(title)
            self.refreshSidebarTitle()
        }
        display.onResize = { [weak self] columns, rows in self?.resize(columns: columns, rows: rows) }
        display.onOutputPressureChange = { [weak self] _ in self?.refreshOutputPause() }
        display.onFailure = { [weak self] in self?.finish(reason: "terminal.display.failed") }
    }

    func start(environment: [String: String]? = nil) {
        guard state != .active else { return }
        reports = TerminalProgramReports()
        programStatus = nil
        windowTitle = nil
        refreshSidebarTitle()
        updateTitle(ShellHost.defaultTitle(environment: environment))
        shellTitle = title
        display.reset()
        do {
            try host.launch(in: directory, environment: environment,
                            enableSixel: TerminalProfileStore.shared.inlineImagesEnabled, tabID: trusted == nil ? nil : id)
            let grid = Grid(columns: localGrid.columns, rows: localGrid.rows)
            let pixels = pixelSize(for: grid)
            try host.open(columns: grid.columns, rows: grid.rows, pixels: pixels)
            terminalGrid = grid
            terminalPixels = pixels
            state = .active
            // Each shell session starts approved for jika commands until it closes or its approval is revoked.
            if let helper = host.processID { trusted?.add(self, processID: helper) }
        } catch { finish(reason: (error as? ShellHostError)?.key ?? error.localizedDescription) }
    }

    func sendInput(_ bytes: Data) {
        guard state == .active else { return }
        // Retain completed tasks across a shell prompt, until the next real
        // keystroke. Automated terminal replies begin with ESC.
        if programStatus == .done || programStatus == .error, let first = bytes.first, first != 0x1b {
            reports.acknowledge()
            publishProgramStatus()
        }
        do { try host.write(bytes) }
        catch { finish(reason: (error as? ShellHostError)?.key ?? error.localizedDescription) }
    }

    private func receiveProgramReport(_ body: String?) {
        guard state == .active else { return }
        let previousTitle = tabTitle
        var event: TerminalProgramStatus?
        if let body { event = reports.receive(body) }
        else { reports.prompt(); windowTitle = nil }
        publishProgramStatus(titleChanged: previousTitle != tabTitle)
        if let event { onProgramEvent?(event) }
    }

    private func publishProgramStatus(titleChanged: Bool = false) {
        refreshSidebarTitle()
        let next = reports.status
        guard programStatus != next || titleChanged else { return }
        programStatus = next
        onTitleChange?()
    }

    func resize(columns: Int, rows: Int) {
        let grid = Grid(columns: columns, rows: rows)
        guard grid.isValid else { return }
        localGrid = (columns, rows)
        let target = remoteGridLocked ? terminalGrid : grid
        let gridChanged = target != terminalGrid
        guard updatePTYGrid(target), gridChanged else { return }
        // The native viewport fits xterm before reporting its grid to Swift. A
        // pending snapshot will be recaptured after a natural resize so the
        // snapshot and the grid sent with it agree.
        bootstrap?.invalidated = true
        relay(target.update)
    }

    func close() {
        if case .closed = state { return }
        finish(reason: "terminal.shell.closed")
    }

    func canAttachRemote(supportsSharedSize: Bool) -> Bool {
        remoteAttachments.isEmpty || (supportsSharedSize && remoteAttachments.values.allSatisfy(\.supportsSharedSize))
    }

    func attachRemote(id: UUID, writable: Bool, columns: Int, rows: Int, supportsSharedSize: Bool,
                      receive: @escaping (RemoteUpdate) -> Void) -> Bool {
        let grid = Grid(columns: columns, rows: rows)
        guard state == .active, grid.isValid, remoteAttachments[id] == nil,
              canAttachRemote(supportsSharedSize: supportsSharedSize) else { return false }
        remoteAttachments[id] = RemoteAttachment(supportsSharedSize: supportsSharedSize, receive: receive,
                                                 writable: writable, preferredGrid: grid)
        if writable && !remoteGridLocked {
            becomeResizeOwner(id, grid: grid)
        } else {
            updateMacViewport()
            publishOwnership()
        }
        beginBootstrapIfNeeded()
        return remoteAttachments[id] != nil
    }

    func detachRemote(id: UUID) {
        guard remoteAttachments.removeValue(forKey: id) != nil else { return }
        if resizeOwner == id { resizeOwner = nil }
        updateAfterDetach()
    }

    /// Refresh only this viewer. Keeping the attachment avoids resizing a running
    /// full-screen program or taking size control away from another viewer.
    func refreshRemote(id: UUID) -> Bool {
        guard state == .active, remoteAttachments[id]?.ready == true else { return false }
        remoteAttachments[id]?.ready = false
        remoteAttachments[id]?.reportedOwnership = nil
        publishOwnership()
        beginBootstrapIfNeeded()
        return true
    }

    func setRemoteOutputPaused(_ paused: Bool, for id: UUID) {
        guard let attachment = remoteAttachments[id], attachment.outputPaused != paused else { return }
        remoteAttachments[id]?.outputPaused = paused
        refreshOutputPause()
    }

    func setRemoteWritable(_ writable: Bool, for id: UUID) {
        guard let attachment = remoteAttachments[id], attachment.writable != writable else { return }
        remoteAttachments[id]?.writable = writable
        if !writable && resizeOwner == id {
            resizeOwner = nil
            if remoteAttachments.count == 1 { restoreMacGrid() }
        }
        // A legacy sole viewer has no explicit take-over command. It can resume
        // controlling the grid as soon as input is granted again.
        if writable && (!remoteGridLocked || !attachment.supportsSharedSize) {
            becomeResizeOwner(id, grid: attachment.preferredGrid)
        } else {
            updateMacViewport()
            publishOwnership()
        }
        refreshOutputPause()
    }

    func sendInput(_ data: Data, from id: UUID) {
        guard let attachment = remoteAttachments[id], attachment.ready, attachment.writable else { return }
        sendInput(data)
    }

    func resizeForPeer(id: UUID, columns: Int, rows: Int) {
        let grid = Grid(columns: columns, rows: rows)
        guard grid.isValid, let attachment = remoteAttachments[id], attachment.ready, attachment.writable else { return }
        remoteAttachments[id]?.preferredGrid = grid
        guard resizeOwner == id, terminalGrid != grid, updatePTYGrid(grid) else { return }
        updateMacViewport()
        relay(grid.update)
    }

    func claimResize(id: UUID, columns: Int, rows: Int) {
        let grid = Grid(columns: columns, rows: rows)
        guard grid.isValid, let attachment = remoteAttachments[id], attachment.ready, attachment.writable,
              attachment.supportsSharedSize else { return }
        remoteAttachments[id]?.preferredGrid = grid
        becomeResizeOwner(id, grid: grid)
    }

    private func becomeResizeOwner(_ id: UUID, grid: Grid) {
        let changed = terminalGrid != grid
        guard updatePTYGrid(grid) else { return }
        resizeOwner = id
        remoteGridLocked = true
        updateMacViewport()
        publishOwnership()
        if changed { relay(grid.update) }
    }

    private func updatePTYGrid(_ grid: Grid) -> Bool {
        guard state == .active else { return false }
        let pixels = pixelSize(for: grid)
        if terminalGrid == grid && terminalPixels == pixels { return true }
        do {
            try host.resize(columns: grid.columns, rows: grid.rows, pixels: pixels)
            terminalGrid = grid
            terminalPixels = pixels
            return true
        } catch {
            finish(reason: (error as? ShellHostError)?.key ?? error.localizedDescription)
            return false
        }
    }

    private func pixelSize(for grid: Grid) -> CGSize? {
        guard host.sixelEnabled else { return nil }
        // A headless shell has a grid before WebKit reports its first font measurement.
        let cell = display.measuredCellSize ?? CGSize(width: 8, height: 16)
        return CGSize(width: ceil(cell.width * CGFloat(grid.columns)),
                      height: ceil(cell.height * CGFloat(grid.rows)))
    }

    private func updateMacViewport() {
        guard remoteGridLocked else { return }
        display.setGrid(columns: terminalGrid.columns, rows: terminalGrid.rows, sharedViewport: sharedViewport)
    }

    private func publishOwnership() {
        for id in Array(remoteAttachments.keys) {
            guard let attachment = remoteAttachments[id] else { continue }
            let ownership = Ownership(canResize: resizeOwner == id, shared: sharedViewport)
            guard attachment.reportedOwnership != ownership else { continue }
            remoteAttachments[id]?.reportedOwnership = ownership
            attachment.receive(ownership.update)
        }
    }

    private func updateAfterDetach() {
        defer { refreshOutputPause() }
        if !remoteAttachments.values.contains(where: { !$0.ready }) { clearBootstrap() }
        if remoteAttachments.isEmpty {
            restoreMacGrid()
        } else {
            updateMacViewport()
            publishOwnership()
        }
    }

    private func restoreMacGrid() {
        guard remoteGridLocked else { return }
        remoteGridLocked = false
        display.releaseGrid()
        resize(columns: localGrid.columns, rows: localGrid.rows)
    }

    private func refreshOutputPause() {
        // Keep room for the frame currently being delivered while the pending
        // snapshot reaches its marker. The local display and attached viewers
        // each have their own low-water notification.
        let snapshotBackpressured = bootstrap.map {
            !$0.invalidated && ($0.bytes >= 96 * 1024 || $0.tail.count >= 3072)
        } ?? false
        // A view-only device must not be able to hold the shell. When it falls
        // too far behind, the sender's queue limit ends its attachment instead.
        host.setOutputPaused(display.isOutputBackpressured || snapshotBackpressured ||
                             remoteAttachments.values.contains { $0.outputPaused && $0.writable })
    }

    private func relay(_ update: RemoteUpdate, byteCount: Int = 0) {
        defer { refreshOutputPause() }
        if let bootstrap, !bootstrap.invalidated {
            if bootstrap.bytes + byteCount > 128 * 1024 || bootstrap.tail.count >= 4096 {
                failBootstrap("screen.display.updating")
            } else {
                self.bootstrap?.bytes += byteCount
                self.bootstrap?.tail.append(update)
            }
        }
        for id in Array(remoteAttachments.keys) {
            guard let attachment = remoteAttachments[id], attachment.ready else { continue }
            attachment.receive(update)
        }
    }

    private func beginBootstrapIfNeeded() {
        guard bootstrap == nil, remoteAttachments.values.contains(where: { !$0.ready }) else { return }
        let request = Bootstrap(grid: terminalGrid)
        bootstrap = request
        bootstrapTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) }
            catch { return }
            guard let self, self.bootstrap?.id == request.id else { return }
            self.failBootstrap("screen.capture.retry")
        }
        // Capture after all earlier xterm updates. Later output keeps flowing
        // to the Mac and active remotes while only new attachments need a tail.
        display.captureSnapshot { [weak self] result in
            self?.completeBootstrap(request.id, result: result)
        }
    }

    private func completeBootstrap(_ id: UUID, result: Result<Data, Error>) {
        guard let request = bootstrap, request.id == id else { return }
        defer { refreshOutputPause() }
        if request.invalidated {
            clearBootstrap()
            beginBootstrapIfNeeded()
            return
        }
        guard case .success(let snapshot) = result else {
            failBootstrap("screen.capture.retry")
            return
        }
        let waiting = remoteAttachments.compactMap { $0.value.ready ? nil : $0.key }
        clearBootstrap()
        for id in waiting {
            guard let attachment = remoteAttachments[id] else { continue }
            attachment.receive(request.grid.update)
            guard remoteAttachments[id] != nil else { continue }
            attachment.receive(.opened(snapshot: snapshot))
            for update in request.tail {
                guard remoteAttachments[id] != nil else { break }
                attachment.receive(update)
            }
            remoteAttachments[id]?.ready = true
        }
    }

    private func failBootstrap(_ reason: String) {
        clearBootstrap()
        let waiting = remoteAttachments.filter { !$0.value.ready }
        for id in waiting.keys {
            remoteAttachments.removeValue(forKey: id)
            if resizeOwner == id { resizeOwner = nil }
        }
        updateAfterDetach()
        for attachment in waiting.values { attachment.receive(.failed(reason)) }
    }

    private func clearBootstrap() {
        bootstrapTimeout?.cancel()
        bootstrapTimeout = nil
        bootstrap = nil
    }

    private func finish(reason: String, shellExited: Bool = false) {
        notificationsEnabled = false
        trusted?.remove(id)
        host.stop()
        let attachments = remoteAttachments.values
        remoteAttachments.removeAll()
        clearBootstrap()
        resizeOwner = nil
        let wasLocked = remoteGridLocked
        remoteGridLocked = false
        reports.prompt()
        programStatus = reports.status
        state = .closed(reason)
        if wasLocked { display.releaseGrid() }
        for attachment in attachments { attachment.receive(.failed(reason)) }
        if shellExited, case .closed = state { onShellExit?() }
    }

    private func updateTitle(_ name: String) {
        let title = TerminalTabInfo(id: id, number: number, title: name).title
        guard self.title != title else { return }
        self.title = title
        if title == shellTitle {
            windowTitle = nil
            reports.prompt()
            publishProgramStatus()
        }
        onTitleChange?()
    }
}
