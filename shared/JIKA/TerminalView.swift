import Combine
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#else
import GameController
#endif

#if os(iOS)
enum TerminalPhoneKeyboardMode: String { case closed, custom, system }

private struct TerminalDraftRequest: Identifiable {
    let id = UUID()
    let revision: UUID
    enum Kind {
        case dictation(systemKeyboard: Bool)
        case password
    }
    let kind: Kind
}
#endif

@MainActor
final class TerminalDisplay: ObservableObject {
    private static let outputHighWatermark = 256 * 1024
    private static let outputLowWatermark = 128 * 1024
    private static let outputHardLimit = 1024 * 1024

    fileprivate let isHost: Bool
    @Published fileprivate(set) var revision = UUID()
    @Published fileprivate(set) var renderError: String?
    @Published var imagePasteError: String?
    @Published private(set) var uploadingTerminalImage = false
    private(set) var imagePastePresentation = UUID()
    private var imageUpload: Task<Void, Never>?
    #if os(iOS)
    fileprivate weak var imagePasteSession: SessionModel?
    #endif
    fileprivate var columns = 80
    fileprivate var rows = 24
    private(set) var measuredStableGrid: (columns: Int, rows: Int)?
    private(set) var measuredCellSize: CGSize?
    fileprivate enum Update {
        case output(Data)
        case grid(Int?, Int?, sharedViewport: Bool)
        case snapshot((Result<Data, Error>) -> Void)
    }

    init(isHost: Bool = false) {
        self.isHost = isHost
    }

    var canInsertImagePath: Bool {
        guard renderError == nil, let surface = storedSurface, surface.acceptsPaste,
              surface.webView.window != nil else { return false }
        #if os(iOS)
        return inputDraft == nil
        #else
        return true
        #endif
    }

    func beginImageUpload(_ upload: @escaping @MainActor () async -> Void) {
        let presentation = imagePastePresentation
        uploadingTerminalImage = true
        imageUpload = Task {
            if !Task.isCancelled { await upload() }
            if imagePastePresentation == presentation {
                imageUpload = nil
                uploadingTerminalImage = false
            }
        }
    }

    func cancelImagePaste() {
        imagePastePresentation = UUID()
        imageUpload?.cancel()
        imageUpload = nil
        if uploadingTerminalImage { uploadingTerminalImage = false }
        if imagePasteError != nil { imagePasteError = nil }
        // The representable may be hiding during a SwiftUI update. Refresh the
        // paste controls on the next turn so they capture the new presentation.
        Task { @MainActor [weak self] in self?.objectWillChange.send() }
    }

    @discardableResult
    func pasteImageFilePath(_ path: String, into revision: UUID, isCurrent: () -> Bool = { true }) async -> Bool {
        let presentation = imagePastePresentation
        guard self.revision == revision, canInsertImagePath, !Task.isCancelled, isCurrent(),
              let argument = TerminalImagePath.shellArgument(path), let surface = storedSurface else { return false }
        // Query the live renderer. Submit from Swift so the original attachment can be checked
        // again after WebKit replies, before any bytes enter the shell.
        let mode = try? await surface.webView.callAsyncJavaScript("return peerTerminal.imagePasteBracketed()",
                                                                  arguments: [:], in: nil, contentWorld: .page)
        guard let bracketed = mode as? Bool, presentation == imagePastePresentation, self.revision == revision,
              canInsertImagePath, !Task.isCancelled, isCurrent(), let onInput else { return false }
        let input = bracketed ? "\u{1b}[200~" + argument + "\u{1b}[201~" : argument
        onInput(Data(input.utf8))
        return true
    }

    func setGrid(columns: Int, rows: Int, sharedViewport: Bool = false) {
        guard (1...500).contains(columns), (1...300).contains(rows) else { return }
        queueGrid(.grid(columns, rows, sharedViewport: sharedViewport))
    }

    func releaseGrid() { queueGrid(.grid(nil, nil, sharedViewport: false)) }

    #if os(macOS)
    func findText(_ query: String, previous: Bool = false, incremental: Bool = false) async -> Bool {
        guard let webView = storedSurface?.webView else { return false }
        let result: Any? = try? await webView.callAsyncJavaScript("return peerTerminal.findText(query, previous, incremental)",
            arguments: ["query": query, "previous": previous, "incremental": incremental], in: nil, contentWorld: .page)
        return result as? Bool == true
    }

    func dismissSearch() {
        guard let renderer = storedSurface else { return }
        renderer.webView.evaluateJavaScript("peerTerminal.findText('', false, false)") { [weak renderer] _, _ in
            // SwiftUI relinquishes the search field editor when it removes the bar.
            // Restore this window's input target without activating the window.
            guard let renderer, renderer.webView.window?.isVisible == true,
                  !(renderer.webView.window?.firstResponder is NSTextView) else { return }
            renderer.focusSelectedPane()
        }
    }
    #endif

    private func queueGrid(_ change: Update) {
        guard renderError == nil else { return }
        // Preserve wire order. A resize arriving after a snapshot must not be
        // applied while that snapshot is still being parsed at the old size.
        if case .grid = pending.last { pending.removeLast() }
        guard pending.count < 4096 else { failBacklog(); return }
        pending.append(change)
        surface.drain()
    }

    func captureSnapshot(_ completion: @escaping (Result<Data, Error>) -> Void) {
        guard renderError == nil, pending.count < 4096 else {
            completion(.failure(TerminalSnapshotError.unavailable))
            return
        }
        // Serialize at this point in the display stream, before any later
        // resize or output can change the screen copied to the joining peer.
        pending.append(.snapshot(completion))
        surface.drain()
    }

    func snapshot() async throws -> Data {
        let deadline = ContinuousClock.now + .seconds(8)
        var response: Result<Data, Error>?
        captureSnapshot { response = $0 }
        while response == nil {
            try await Task.sleep(for: .milliseconds(20))
            guard ContinuousClock.now < deadline else { throw TerminalSnapshotError.unavailable }
        }
        guard let response else { throw TerminalSnapshotError.unavailable }
        return try response.get()
    }
    private var pending: [Update] = []
    private var queuedBytes = 0
    private var storedSurface: TerminalSurface?
    private(set) var isOutputBackpressured = false
    var onOutputPressureChange: ((Bool) -> Void)?
    var onOutputConsumed: ((Int) -> Void)?
    var onInput: ((Data) -> Void)?
    #if os(macOS)
    var onProgramReport: ((String?) -> Void)?
    var onWindowTitle: ((String) -> Void)?
    #endif
    var onResize: ((Int, Int) -> Void)?
    var onRemoteResize: ((Int, Int, Int, Int) -> Void)?
    fileprivate func reportViewport(columns: Int, rows: Int, stableColumns: Int, stableRows: Int,
                                    cellSize: CGSize?, enabled: Bool) {
        self.columns = columns
        self.rows = rows
        measuredStableGrid = (stableColumns, stableRows)
        measuredCellSize = cellSize
        if enabled { notifyViewport() }
    }

    fileprivate func notifyViewport() {
        if let onRemoteResize {
            let size = measuredStableGrid ?? (columns, rows)
            onRemoteResize(columns, rows, size.columns, size.rows)
        } else {
            onResize?(columns, rows)
        }
    }
    var onFailure: (() -> Void)?
    #if os(iOS)
    var onSwitchTab: ((Bool) -> Void)?
    fileprivate var phoneKeyboardMode: TerminalPhoneKeyboardMode = .closed
    fileprivate private(set) var keyboardPresentationID: UUID?
    fileprivate func beginKeyboardPresentation(_ id: UUID) {
        guard keyboardPresentationID != id else { return }
        keyboardPresentationID = id
        if inputDraft != nil { inputDraft = nil }
        phoneKeyboardMode = .closed
        storedSurface?.closePhoneKeyboard()
    }
    @Published fileprivate var menuRequests = 0
    @Published fileprivate(set) var keyboardControlsHeight: CGFloat = 57
    @Published fileprivate var closedRowLayout: TerminalClosedRowLayout?
    @Published fileprivate var pasteKeyFrame: CGRect?
    fileprivate func dismissShortcuts() {
        storedSurface?.webView.evaluateJavaScript("window.peerTerminal?.dismissShortcuts()")
    }
    @Published fileprivate var inputDraft: TerminalDraftRequest?

    var hasInputDraft: Bool { inputDraft != nil }

    @Published fileprivate(set) var accessoryModifiers: [String: String] = [:]

    func acceptsSharedAccessory(target: UUID) -> Bool {
        revision == target && storedSurface?.acceptsSharedAccessoryInput == true
    }

    func pasteFromSharedAccessory(_ text: String, target: UUID) -> Bool {
        acceptsSharedAccessory(target: target) && paste(text, into: target)
    }

    func sharedAccessoryImagePaste(target: UUID) -> RemotePasteImageHandler? {
        guard acceptsSharedAccessory(target: target), let session = imagePasteSession,
              let attachment = session.terminalImagePasteTarget(for: self) else { return nil }
        return { [weak self, weak session] result in
            guard let self, let session, acceptsSharedAccessory(target: target),
                  session.terminalImagePasteTarget(for: self) == attachment else { return }
            session.pasteTerminalImage(result, into: attachment)
        }
    }

    func performSharedAccessoryKey(_ key: String, target: UUID) {
        guard acceptsSharedAccessory(target: target) else { return }
        storedSurface?.webView.callAsyncJavaScript("peerTerminal.performSharedAccessoryKey(key)",
            arguments: ["key": key], in: nil, in: .page, completionHandler: nil)
    }

    func sendKeyboardInput(_ frame: GuestInputFrame, fromDefinition: Bool) {
        guard let surface = storedSurface, surface.acceptsSharedKeyboardInput else { return }
        let name: String
        let literal: String?
        let modifiers: [GuestInputFrame.Modifier]
        switch frame {
        case let .text(text):
            name = ""
            literal = text
            modifiers = []
        case let .key(key, flags):
            name = key.rawValue
            literal = key.printableText(shifted: flags.contains(.shift))
            modifiers = flags
        default: return
        }
        surface.webView.callAsyncJavaScript("peerTerminal.sendSharedKeyboardKey(name, literal, flags, fromDefinition)",
            arguments: ["name": name, "literal": literal as Any? ?? NSNull(), "flags": modifiers.map(\.rawValue),
                        "fromDefinition": fromDefinition],
            in: nil, in: .page, completionHandler: nil)
    }

    func showKeyboardShortcuts() {
        guard let surface = storedSurface, surface.acceptsSharedKeyboardInput else { return }
        surface.webView.evaluateJavaScript("peerTerminal.toggleSharedKeyboardShortcuts()")
    }

    func dismissInputDraft() {
        inputDraft = nil
    }

    func cancelDictationDraft() {
        if case .dictation = inputDraft?.kind { dismissInputDraft() }
    }

    fileprivate func resumeKeyboardAfterDraft() {
        storedSurface?.closeDraftEditor()
    }

    @discardableResult
    func paste(_ text: String, into expectedRevision: UUID) -> Bool {
        guard revision == expectedRevision, inputDraft == nil, !text.isEmpty,
              let surface = storedSurface, surface.acceptsPaste else { return false }
        surface.webView.callAsyncJavaScript("peerTerminal.paste(text)", arguments: ["text": text],
                                           in: nil, in: .page, completionHandler: nil)
        return true
    }

    func pasteFromDoubleTap(using pasteboard: UIPasteboard, history: RemotePasteHistory) {
        guard let surface = storedSurface, surface.acceptsDoubleTapPaste else { return }
        let imageTarget = imagePasteSession?.terminalImagePasteTarget(for: self)
        guard pasteboard.hasStrings || (imageTarget != nil && pasteboard.hasImages) else { return }
        let targetRevision = revision
        loadRemotePaste(from: pasteboard.itemProviders, onPasteImage: imageTarget.map { target in
            { [weak self, weak surface] result in
                guard surface?.acceptsDoubleTapPaste == true else { return }
                self?.imagePasteSession?.pasteTerminalImage(result, into: target)
            }
        }) { [weak self, weak surface] text in
            guard let self, surface?.acceptsDoubleTapPaste == true else { return }
            history.send(text, recording: true) { self.paste($0, into: targetRevision) }
        }
    }

    fileprivate func setDraftKeyboardLayout(_ mode: VoiceDraftKeyboardMode, height: CGFloat, request: TerminalDraftRequest) {
        guard inputDraft?.id == request.id, let storedSurface else { return }
        storedSurface.webView.callAsyncJavaScript("peerTerminal.setDraftKeyboardLayout(mode, height)",
            arguments: ["mode": mode.rawValue, "height": Double(height)], in: nil, in: .page, completionHandler: nil)
    }

    fileprivate func prepareDictationInput(_ text: String, request: TerminalDraftRequest) async -> Data? {
        guard inputDraft?.id == request.id, revision == request.revision, let storedSurface else { return nil }
        let bytes = await storedSurface.prepareDraftPaste(text)
        guard !Task.isCancelled, inputDraft?.id == request.id, revision == request.revision else { return nil }
        return bytes
    }
    #endif
    #if os(macOS)
    fileprivate private(set) var isHostRunning = false
    fileprivate(set) var hasTextSelection = false
    var desktopWebView: WKWebView? { storedSurface?.webView }
    var canPaste: Bool { storedSurface?.acceptsPaste == true }

    func setHostRunning(_ running: Bool) {
        guard isHost, isHostRunning != running else { return }
        isHostRunning = running
        storedSurface?.updateDesktopPresentation()
    }
    #endif

    fileprivate var surface: TerminalSurface {
        if let storedSurface { return storedSurface }
        let surface = TerminalSurface(display: self)
        storedSurface = surface
        return surface
    }

    func append(_ data: Data) {
        guard !data.isEmpty, renderError == nil else { return }
        guard data.count <= Self.outputHardLimit - queuedBytes else { failBacklog(); return }
        queuedBytes += data.count
        var start = data.startIndex
        while start < data.endIndex {
            var batch = Data()
            if case let .output(last) = pending.last, last.count < 32 * 1024 {
                pending.removeLast()
                batch = last
            }
            let count = min(32 * 1024 - batch.count, data.endIndex - start)
            batch.append(data[start..<(start + count)])
            pending.append(.output(batch))
            start += count
        }
        updateOutputPressure()
        surface.drain()
    }

    fileprivate func nextUpdate() -> Update? {
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    fileprivate func didConsumeOutput(_ count: Int) {
        // The WebKit write may finish after the display failed and discarded the queue.
        guard renderError == nil, count <= queuedBytes else { return }
        queuedBytes -= count
        onOutputConsumed?(count)
        updateOutputPressure()
    }

    private func updateOutputPressure() {
        let pressured = isOutputBackpressured ? queuedBytes > Self.outputLowWatermark : queuedBytes >= Self.outputHighWatermark
        guard isOutputBackpressured != pressured else { return }
        isOutputBackpressured = pressured
        onOutputPressureChange?(pressured)
    }

    private func failBacklog() {
        fail(L("terminal.output.backpressure"))
    }

    fileprivate func fail(_ message: String) {
        guard renderError == nil else { return }
        renderError = message
        discardPendingUpdates()
        onFailure?()
    }

    func reset() {
        cancelImagePaste()
        #if os(iOS)
        cancelDictationDraft()
        pasteKeyFrame = nil
        closedRowLayout = nil
        #endif
        #if os(macOS)
        hasTextSelection = false
        #endif
        storedSurface?.invalidate()
        storedSurface = nil
        discardPendingUpdates()
        renderError = nil
        columns = 80
        rows = 24
        measuredStableGrid = nil
        measuredCellSize = nil
        revision = UUID()
    }

    private func discardPendingUpdates() {
        let discarded = pending
        pending.removeAll()
        queuedBytes = 0
        updateOutputPressure()
        for case .snapshot(let completion) in discarded {
            completion(.failure(TerminalSnapshotError.unavailable))
        }
    }
}

private enum TerminalSnapshotError: LocalizedError {
    case unavailable
    var errorDescription: String? { L("terminal.sync.failed") }
}

@MainActor
private final class TerminalReceiver: NSObject, WKScriptMessageHandler {
    weak var surface: TerminalSurface?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let value = message.body as? [String: Any] else { return }
        surface?.receive(value)
    }
}

#if os(macOS)
@MainActor
private final class DesktopTerminalWebView: WKWebView {
    // WKWebView's under-page color controls overscroll. On macOS the composited
    // page has a separate backing switch; use a solid theme if it is unavailable.
    var supportsClearPage: Bool { responds(to: NSSelectorFromString("_setDrawsBackground:")) }
    override var isOpaque: Bool { !supportsClearPage }
    var onWindowChange: (() -> Void)?
    var canDropImageFile: (() -> Bool)?
    var onImageFileDrop: ((URL) -> Bool)?
    private weak var observedWindow: NSWindow?
    private var isFileDrag = false
    private var draggedImageFile: URL?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let pasteboard = sender.draggingPasteboard
        isFileDrag = pasteboard.availableType(from: [.fileURL]) != nil
        guard isFileDrag else { return super.draggingEntered(sender) }
        draggedImageFile = Self.imageFile(from: pasteboard)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard isFileDrag else { return super.draggingUpdated(sender) }
        guard draggedImageFile != nil, canDropImageFile?() == true, sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if !isFileDrag { super.draggingExited(sender) }
        isFileDrag = false
        draggedImageFile = nil
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isFileDrag ? draggingUpdated(sender) == .copy : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard isFileDrag else { return super.performDragOperation(sender) }
        defer { draggedImageFile = nil; isFileDrag = false }
        guard draggingUpdated(sender) == .copy, let file = Self.imageFile(from: sender.draggingPasteboard) else { return false }
        return onImageFileDrop?(file) == true
    }

    private static func imageFile(from pasteboard: NSPasteboard) -> URL? {
        guard let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              files.count == 1, let file = files.first, file.isFileURL,
              TerminalImagePath.shellArgument(file.path) != nil,
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              values.isRegularFile == true, values.contentType?.conforms(to: .image) == true else { return nil }
        return file
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: observedWindow)
        }
        observedWindow = window
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        onWindowChange?()
    }

    @objc private func windowVisibilityChanged(_ notification: Notification) { onWindowChange?() }
}
#else
private final class MobileTerminalWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}
#endif

@MainActor
enum TerminalKeyboardLocalization {
    static let script: WKUserScript = {
        let keys = [
            "keyboard.backspace", "keyboard.command", "keyboard.control.hint", "keyboard.cursor.pad",
            "keyboard.custom.open", "keyboard.custom.title", "keyboard.definition.unavailable",
            "keyboard.definition.host.unsupported", "keyboard.dictation", "keyboard.down",
            "keyboard.escape", "keyboard.hide", "keyboard.left", "keyboard.menu",
            "keyboard.modifier.hint", "keyboard.modifier.locked.suffix",
            "keyboard.modifier.once.suffix", "keyboard.number.row", "keyboard.page.pad",
            "keyboard.password.input.hold", "keyboard.return", "keyboard.right", "keyboard.shift.tab", "keyboard.shortcuts",
            "keyboard.shortcuts.hold", "keyboard.show", "keyboard.space", "keyboard.system.open",
            "keyboard.tab", "keyboard.terminal.keys", "keyboard.up", "terminal.mac.title"
        ]
        var labels = Dictionary(uniqueKeysWithValues: keys.map {
            ($0, Bundle.main.localizedString(forKey: $0, value: nil, table: nil))
        })
        labels["lang"] = Bundle.main.preferredLocalizations.first ?? "en"
        let data = (try? JSONEncoder().encode(labels)) ?? Data("{}".utf8)
        return WKUserScript(source: "window.jikaTerminalLabels = " + String(decoding: data, as: UTF8.self),
                            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }()
}

@MainActor
private struct TerminalFileLinks {
    let roots: [String]
    let home: String?
    let open: (String) -> Void

    init?(files: FileTransferSession, onOpen: @escaping (SharedFolderLocation) -> Void) {
        guard !files.terminalPathRoots.isEmpty, let grant = files.grant else { return nil }
        roots = files.terminalPathRoots
        home = files.terminalHome
        open = { [weak files] path in
            if files?.grant == grant, let location = files?.terminalLocation(for: path) { onOpen(location) }
        }
    }
}

@MainActor
private final class TerminalLinkHandler {
    var openURL: ((URL) -> Void)?
    var fileLinks: TerminalFileLinks?
    #if os(iOS)
    var keyboardModeChanged: ((TerminalPhoneKeyboardMode) -> Void)?
    #endif
}

@MainActor
private final class TerminalSurface: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private weak var display: TerminalDisplay?
    private let isHost: Bool
    private let page: URL?
    private var ready = false
    private var inlineImagesEnabled = false
    private var inlineImagesObservation: AnyCancellable?
    private weak var linkHandler: TerminalLinkHandler?
    private var linksEnabled = false
    private var sharedPathRoots: [String] = []
    private var sharedPathHome: String?
    func setURLHandler(_ handler: TerminalLinkHandler) {
        let roots = handler.fileLinks?.roots ?? []
        let home = handler.fileLinks?.home
        let changed = linksEnabled != (handler.openURL != nil) || sharedPathRoots != roots || sharedPathHome != home
        linksEnabled = handler.openURL != nil
        sharedPathRoots = roots
        sharedPathHome = home
        linkHandler = handler
        if ready && changed { applyURLHandler() }
    }

    private func applyURLHandler() {
        #if os(iOS)
        let visible = pageVisible
        #else
        let visible = viewportVisible
        #endif
        webView.callAsyncJavaScript("peerTerminal.setWebLinksEnabled(web); peerTerminal.setSharedPathRoots(roots, home)",
                                    arguments: ["web": linksEnabled && visible, "roots": visible ? sharedPathRoots : [],
                                                "home": visible ? sharedPathHome ?? "" : ""],
                                    in: nil, in: .page, completionHandler: nil)
    }
    private var writing = false
    private var enabled = false
    private var backgroundReplies = false
    private var appearance = TerminalAppearance.standard
    #if os(iOS)
    private var pageVisible = false
    private var paneFocused = true
    private var reportsInactiveViewport = false
    private var keyboardVisible = false
    private var keyboardRequest = 0
    private var systemKeyboardDismissal: Int?
    private var systemKeyboardPresented = false
    private var sharedKeyboardMode: TerminalPhoneKeyboardMode?
    private var usesSharedKeyboard = false
    private var portraitFull = TerminalKeyboardPreferences.portraitFull
    private var keyboardChoice: KeyboardLayoutChoice?
    private var keyboardRevision: Data?
    private var keyboardDefinition: [String: Any]?
    private var landscapeFull = TerminalKeyboardPreferences.landscapeFull
    private var repeatDelayMilliseconds = TerminalKeyboardPreferences.repeatDelayMilliseconds(for: .terminal)
    private var keyboardGeometry: (dimensions: [CGFloat], display: KeyboardLayoutDisplay)?
    private var unobscuredViewport: (height: CGFloat, bottomInset: CGFloat)?
    private var accessoryObservation: AnyCancellable?
    #else
    private var profileObservation: AnyCancellable?
    private var selected = false
    private var running = false
    private var viewportVisible = false
    private var pendingHostViewport: CGSize?
    private weak var imagePasteSession: SessionModel?
    #endif
    private var valid = true
    var acceptsPaste: Bool {
        #if os(iOS)
        valid && ready && enabled && pageVisible && !isHost && webView.window != nil
        #else
        valid && ready && enabled
        #endif
    }

    #if os(iOS)
    var acceptsSharedAccessoryInput: Bool {
        acceptsPaste && paneFocused && usesSharedKeyboard && display?.phoneKeyboardMode != .custom && display?.inputDraft == nil
    }

    var acceptsSharedKeyboardInput: Bool {
        acceptsPaste && paneFocused && usesSharedKeyboard && display?.phoneKeyboardMode == .custom && display?.inputDraft == nil
    }

    var acceptsDoubleTapPaste: Bool {
        guard acceptsPaste, let display, display.inputDraft == nil,
              let state = webView.window?.windowScene?.activationState else { return false }
        // The system paste confirmation may briefly make the current scene inactive.
        return state == .foregroundActive || state == .foregroundInactive
    }
    #endif

    init(display: TerminalDisplay) {
        self.display = display
        isHost = display.isHost
        page = Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle")?
            .appendingPathComponent("terminal.html")
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(TerminalKeyboardLocalization.script)
        configuration.websiteDataStore = .nonPersistent()
        #if os(iOS)
        configuration.userContentController.addUserScript(ProgrammingAccessory.terminalScript)
        configuration.dataDetectorTypes = []
        #else
        // A terminal can still receive output while its workspace is closed.
        configuration.preferences.inactiveSchedulingPolicy = .none
        #endif
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let receiver = TerminalReceiver()
        configuration.userContentController.add(receiver, name: "terminalEvents")
        #if os(macOS)
        let desktopView = DesktopTerminalWebView(frame: .zero, configuration: configuration)
        webView = desktopView
        #else
        webView = MobileTerminalWebView(frame: .zero, configuration: configuration)
        #endif
        super.init()
        inlineImagesObservation = TerminalProfileStore.shared.$inlineImagesEnabled.sink { [weak self] enabled in
            guard let self else { return }
            inlineImagesEnabled = enabled
            if ready { applyInlineImages() }
        }
        #if os(macOS)
        if desktopView.supportsClearPage {
            desktopView.setValue(false, forKey: "drawsBackground")
            desktopView.underPageBackgroundColor = .clear
        }
        profileObservation = TerminalProfileStore.shared.$profile.sink { [weak self] in self?.setAppearance($0) }
        desktopView.onWindowChange = { [weak self] in self?.updateDesktopPresentation() }
        if !desktopView.registeredDraggedTypes.contains(.fileURL) {
            desktopView.registerForDraggedTypes(desktopView.registeredDraggedTypes + [.fileURL])
        }
        desktopView.canDropImageFile = { [weak self] in self?.canDropImageFile == true }
        desktopView.onImageFileDrop = { [weak self] file in self?.dropImageFile(file) == true }
        updateDesktopPresentation()
        #endif
        receiver.surface = self
        webView.navigationDelegate = self
        webView.allowsLinkPreview = false
        #if os(iOS)
        accessoryObservation = TerminalAccessoryPreferences.shared.$layout.sink { [weak self] layout in
            self?.applyAccessoryLayout(layout)
        }
        webView.scrollView.isScrollEnabled = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        #endif
        if let page {
            webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        } else {
            Task { @MainActor [weak self] in self?.reportFailure() }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let localPage = navigationAction.targetFrame?.isMainFrame == true &&
            navigationAction.request.url?.standardizedFileURL == page?.standardizedFileURL
        decisionHandler(localPage && navigationAction.navigationType == .other ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // If initialization failed (for example a missing bundled script), didFinish
        // still fires even though no "ready" message ever arrives.
        webView.evaluateJavaScript("typeof window.peerTerminal === 'object'") { [weak self] result, _ in
            if result as? Bool != true { self?.reportFailure() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { reportFailure() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { reportFailure() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reportFailure() }

    fileprivate func receive(_ message: [String: Any]) {
        guard valid, let type = message["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            #if os(iOS)
            let touchControls = true
            #else
            let touchControls = false
            #endif
            webView.evaluateJavaScript("peerTerminal.setHost(\(isHost), \(touchControls))")
            applyAppearance()
            applyURLHandler()
            applyInlineImages()
            #if os(macOS)
            updateViewport()
            #else
            webView.evaluateJavaScript("peerTerminal.setPaneFocused(\(paneFocused), \(usesSharedKeyboard)); peerTerminal.setKeyboardVisible(\(keyboardVisible))")
            applyAccessoryLayout(TerminalAccessoryPreferences.shared.layout)
            applyCustomKeyboardPreferences()
            applyKeyboardDefinition()
            applyUnobscuredViewport()
            updateKeyboardGeometry()
            #endif
            applyInputMode()
            drain()
        #if os(macOS)
        case "windowTitle":
            guard isHost, ready, let title = message["value"] as? String, title.utf16.count <= 512 else { return }
            display?.onWindowTitle?(title)
        case "programStatus":
            guard isHost, ready, let body = message["value"] as? String, body.utf8.count <= 4087 else { return }
            display?.onProgramReport?(body)
        case "programPrompt":
            guard isHost, ready else { return }
            display?.onProgramReport?(nil)
        #endif
        case "input", "reply":
            #if os(iOS)
            if type == "input", display?.inputDraft != nil { return }
            #endif
            guard type == "input" ? enabled : backgroundReplies,
                  let base64 = message["value"] as? String, base64.utf8.count <= 1368,
                  let bytes = Data(base64Encoded: base64), !bytes.isEmpty, bytes.count <= 1024 else { return }
            display?.onInput?(bytes)
        case "openURL", "openSharedPath":
            guard ready, !isHost, webView.window != nil else { return }
            #if os(iOS)
            guard pageVisible, paneFocused, display?.inputDraft == nil else { return }
            #else
            guard selected, webView.window?.isVisible == true else { return }
            #endif
            if type == "openSharedPath" {
                if let path = message["path"] as? String { linkHandler?.fileLinks?.open(path) }
            } else if let text = message["url"] as? String, text.utf8.count <= 32_768,
                      let url = URL(string: text), BrowserAddress.isWebURL(url) {
                linkHandler?.openURL?(url)
            }
        case "copySelection":
            guard ready, webView.window != nil, let text = message["text"] as? String else { return }
            #if os(iOS)
            guard pageVisible, display?.inputDraft == nil else { return }
            #else
            guard selected, webView.window?.isVisible == true else { return }
            #endif
            _ = CopyButton.copyToClipboard(text)
        #if os(iOS)
        case "accessoryModifiers":
            guard paneFocused, usesSharedKeyboard, let display, let ctrl = message["ctrl"] as? String,
                  let alt = message["alt"] as? String else { return }
            let states = ["ctrl": ctrl, "alt": alt].filter { !$0.value.isEmpty }
            if display.accessoryModifiers != states { display.accessoryModifiers = states }
        case "closedRowLayout":
            guard ready, !isHost, let values = message["layout"] as? [String: CGFloat],
                  let layout = TerminalClosedRowLayout(values), let display, display.closedRowLayout != layout else { return }
            display.closedRowLayout = layout
        case "pasteKeyFrame":
            guard ready, !isHost, let display,
                  let x = message["x"] as? CGFloat, let y = message["y"] as? CGFloat,
                  let width = message["width"] as? CGFloat, let height = message["height"] as? CGFloat,
                  [x, y, width, height].allSatisfy(\.isFinite) else { return }
            let frame = width > 0 && height > 0 ? CGRect(x: x, y: y, width: width, height: height) : nil
            if display.pasteKeyFrame != frame { display.pasteKeyFrame = frame }
        case "systemPaste":
            guard acceptsPaste, display?.inputDraft == nil, let text = message["text"] as? String,
                  !text.isEmpty else { return }
            RemotePasteHistory.shared.record(text)
        case "doubleTapPaste":
            display?.pasteFromDoubleTap(using: .general, history: .shared)
        case "switchTab":
            guard enabled, pageVisible, !isHost, display?.inputDraft == nil,
                  let forward = message["forward"] as? Bool else { return }
            display?.onSwitchTab?(forward)
        case "keyboardPreference":
            guard enabled, pageVisible, display?.inputDraft == nil, let name = message["mode"] as? String,
                  let mode = TerminalPhoneKeyboardMode(rawValue: name) else { return }
            keyboardRequest += 1
            display?.phoneKeyboardMode = mode
            systemKeyboardPresented = mode == .system && keyboardVisible
            linkHandler?.keyboardModeChanged?(mode)
            // Focusing an HTML textarea can leave DOM focus in place while UIKit's
            // input session still belongs to the previous editor or keyboard.
            if mode == .system, webView.window != nil, !keyboardVisible {
                webView.becomeFirstResponder()
                webView.evaluateJavaScript("peerTerminal.showKeyboard('system')")
            }
        case "dictationDraft", "passwordInput":
            guard let systemKeyboard = message["systemKeyboard"] as? Bool else { return }
            openInputDraft(type == "passwordInput" ? .password :
                           .dictation(systemKeyboard: systemKeyboard), systemKeyboard: systemKeyboard)
        case "terminalMenu":
            guard enabled, pageVisible, display?.inputDraft == nil else { return }
            display?.menuRequests += 1
        case "keyboardControlsHeight":
            guard let height = message["height"] as? CGFloat, height.isFinite,
                  (0...webView.bounds.height).contains(height), display?.keyboardControlsHeight != height else { return }
            display?.keyboardControlsHeight = height
            updateKeyboardGeometry()
        #endif
        #if os(macOS)
        case "selection":
            if let selected = message["selected"] as? Bool { display?.hasTextSelection = selected }
        #endif
        case "resize":
            guard let cols = message["cols"] as? Int, (2...500).contains(cols),
                  let rows = message["rows"] as? Int, (1...250).contains(rows) else { return }
            let stableCols = message["stableCols"] as? Int ?? cols
            let stableRows = message["stableRows"] as? Int ?? rows
            guard (2...500).contains(stableCols), (1...250).contains(stableRows) else { return }
            #if os(iOS)
            let reportSize = enabled || reportsInactiveViewport
            #else
            let reportSize = enabled
            #endif
            let cellSize: CGSize?
            if isHost, let width = message["cellWidth"] as? Double, (1...128).contains(width),
               let height = message["cellHeight"] as? Double, (1...128).contains(height) {
                cellSize = CGSize(width: width, height: height)
            } else {
                cellSize = nil
            }
            display?.reportViewport(columns: cols, rows: rows, stableColumns: stableCols, stableRows: stableRows,
                                    cellSize: cellSize, enabled: reportSize)
        #if os(macOS)
        case "hostGridSize":
            guard isHost, selected, let width = message["width"] as? Double,
                  let height = message["height"] as? Double, width.isFinite, height.isFinite,
                  width > 0, height > 0 else { return }
            pendingHostViewport = NSSize(width: width, height: height)
            growSelectedHostWindow()
        case "hostGridReleased":
            pendingHostViewport = nil
        #endif
        default: break
        }
    }

    private func applyInlineImages() {
        webView.evaluateJavaScript("peerTerminal.setInlineImages(\(inlineImagesEnabled))")
    }

    func setActive(_ value: Bool, backgroundReplies: Bool = false) {
        let changed = enabled != value
        guard changed || self.backgroundReplies != backgroundReplies else { return }
        enabled = value
        if changed, !value { display?.cancelImagePaste() }
        self.backgroundReplies = backgroundReplies
        #if os(macOS)
        if changed, !value, let window = webView.window, let responder = window.firstResponder as? NSView,
           responder === webView || responder.isDescendant(of: webView) {
            window.makeFirstResponder(nil)
        }
        #endif
        if ready { applyInputMode() }
        if changed, value { display?.notifyViewport() }
    }

    private func applyInputMode() {
        var script = "peerTerminal.setActive(\(enabled), \(backgroundReplies))"
        #if os(iOS)
        if display?.inputDraft != nil {
            script += "; peerTerminal.setDraftOpen(true)"
        } else if enabled && pageVisible {
            script += "; " + phoneKeyboardPresentationScript()
        }
        #else
        if !enabled { script += "; peerTerminal.hideKeyboard()" }
        #endif
        webView.evaluateJavaScript(script)
        #if os(macOS)
        if enabled { focusSelectedPane() }
        #endif
    }

    #if os(macOS)
    func setPresentation(running: Bool, selected: Bool, imagePasteSession: SessionModel?) {
        self.running = running
        self.selected = selected
        self.imagePasteSession = imagePasteSession
        webView.isHidden = !selected
        updateDesktopPresentation()
    }

    private var canDropImageFile: Bool {
        guard let display, display.canInsertImagePath, !display.uploadingTerminalImage,
              let window = webView.window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil else { return false }
        return isHost || imagePasteSession?.terminalImagePasteTarget(for: display) != nil
    }

    private func dropImageFile(_ file: URL) -> Bool {
        guard canDropImageFile, let display else { return false }
        if isHost {
            let revision = display.revision
            let presentation = display.imagePastePresentation
            Task { [weak self, weak display] in
                guard let self, let display else { return }
                await display.pasteImageFilePath(file.path, into: revision) {
                    self.canDropImageFile && display.imagePastePresentation == presentation
                }
            }
        } else {
            guard let session = imagePasteSession, let target = session.terminalImagePasteTarget(for: display) else { return false }
            session.pasteTerminalImageFile(file, into: target)
        }
        focusSelectedPane()
        return true
    }

    fileprivate func updateDesktopPresentation() {
        guard valid else { return }
        let visible = selected && webView.window != nil
        if visible { growSelectedHostWindow() } else { pendingHostViewport = nil }
        if viewportVisible != visible {
            viewportVisible = visible
            if ready {
                updateViewport()
                applyURLHandler()
            }
        }
        let sessionRunning = isHost ? display?.isHostRunning == true : running
        setActive(visible && sessionRunning, backgroundReplies: isHost && sessionRunning)
    }

    private func updateViewport() {
        webView.evaluateJavaScript("peerTerminal.setViewportActive(\(viewportVisible))")
    }

    private func growSelectedHostWindow() {
        guard let target = pendingHostViewport, selected, isHost, let window = webView.window,
              window is TerminalGridWindow, window.isVisible, !window.isMiniaturized,
              let screen = window.screen, webView.bounds.width > 0, webView.bounds.height > 0 else { return }
        pendingHostViewport = nil
        guard !window.inLiveResize, !window.styleMask.contains(.fullScreen), !window.isZoomed else { return }
        let frame = window.frame
        let requested = CGSize(width: target.width + frame.width - webView.bounds.width,
                               height: target.height + frame.height - webView.bounds.height)
        let grown = TerminalGridWindowGeometry.grownFrame(frame, requested: requested, on: screen.visibleFrame)
        if grown != frame { window.setFrame(grown, display: true) }
    }

    fileprivate func focusSelectedPane() {
        DispatchQueue.main.async { [weak self] in
            guard let self, valid, enabled, let window = webView.window,
                  window.makeFirstResponder(webView) else { return }
            webView.evaluateJavaScript("peerTerminal.showKeyboard()")
        }
    }
    #endif

    func setAppearance(_ newValue: TerminalAppearance) {
        guard valid, appearance != newValue else { return }
        appearance = newValue
        if ready { applyAppearance() }
    }

    private func applyAppearance() {
        let options: [String: Any] = [
            "theme": appearance.theme.rawValue,
            "ansi": appearance.theme.ansi,
            "fontFamily": appearance.fontFamily.css,
            "scrollback": appearance.scrollback,
            "cursorStyle": appearance.cursorStyle.rawValue,
            "cursorBlink": appearance.cursorBlink,
            "optionAsMeta": appearance.optionAsMeta,
            "visualBell": appearance.visualBell,
            "nativeBackground": usesNativeBackground
        ]
        webView.callAsyncJavaScript(
            "peerTerminal.setAppearance(fontSize, foreground, background, options)",
            arguments: ["fontSize": appearance.fontSize, "foreground": appearance.foreground,
                        "background": appearance.background, "options": options],
            in: nil, in: .page, completionHandler: nil
        )
    }

    #if os(macOS)
    private var usesNativeBackground: Bool { (webView as? DesktopTerminalWebView)?.supportsClearPage == true }
    #else
    private var usesNativeBackground: Bool { false }

    private func applyAccessoryLayout(_ layout: TerminalAccessoryLayout) {
        guard valid, ready else { return }
        webView.callAsyncJavaScript("peerTerminal.setAccessoryLayout(ids)", arguments: ["ids": layout.visibleIDs],
                                    in: nil, in: .page, completionHandler: nil)
    }

    func setCustomKeyboardPreferences(portraitFull: Bool, landscapeFull: Bool, repeatDelayMilliseconds: Int) {
        guard self.portraitFull != portraitFull || self.landscapeFull != landscapeFull ||
                self.repeatDelayMilliseconds != repeatDelayMilliseconds else { return }
        self.portraitFull = portraitFull
        self.landscapeFull = landscapeFull
        self.repeatDelayMilliseconds = repeatDelayMilliseconds
        if ready { applyCustomKeyboardPreferences() }
    }

    private func applyCustomKeyboardPreferences() {
        webView.evaluateJavaScript("peerTerminal.setCustomKeyboardPreferences(\(portraitFull), \(landscapeFull), \(repeatDelayMilliseconds))")
    }

    func setKeyboardLayout(_ layout: ActiveKeyboardLayout) {
        if keyboardChoice == layout.choice, keyboardRevision == layout.revision {
            if layout.revision != nil || (keyboardDefinition == nil && layout.definition == nil) { return }
            if let previous = keyboardDefinition, let next = layout.definition,
               (previous as NSDictionary).isEqual(to: next) { return }
        }
        keyboardChoice = layout.choice
        keyboardRevision = layout.revision
        keyboardDefinition = layout.definition
        if ready { applyKeyboardDefinition() }
    }

    private func applyKeyboardDefinition() {
        webView.callAsyncJavaScript("peerTerminal.setKeyboardDefinition(definition, id)",
                                    arguments: ["definition": keyboardDefinition as Any? ?? NSNull(),
                                                "id": keyboardChoice?.fileID.uuidString as Any? ?? NSNull()],
                                    in: nil, in: .page, completionHandler: nil)
    }

    func updateUnobscuredViewport(height: CGFloat, bottomInset: CGFloat) {
        guard valid, height.isFinite, height > 0, bottomInset.isFinite, (0..<height).contains(bottomInset),
              unobscuredViewport.map({ $0 != (height, bottomInset) }) ?? true else { return }
        unobscuredViewport = (height, bottomInset)
        if ready { applyUnobscuredViewport() }
    }

    private func applyUnobscuredViewport() {
        guard let size = unobscuredViewport else { return }
        webView.callAsyncJavaScript("peerTerminal.setUnobscuredViewport(height, bottomInset)",
                                    arguments: ["height": Double(size.height), "bottomInset": Double(size.bottomInset)],
                                    in: nil, in: .page, completionHandler: nil)
    }

    func setPanePresentation(focused: Bool, sharedMode: TerminalPhoneKeyboardMode?, usesSharedKeyboard: Bool,
                             reportsViewport: Bool) {
        if reportsInactiveViewport != reportsViewport {
            reportsInactiveViewport = reportsViewport
            if reportsViewport { display?.notifyViewport() }
        }
        guard paneFocused != focused || self.usesSharedKeyboard != usesSharedKeyboard || sharedKeyboardMode != sharedMode else { return }
        let next = focused ? sharedMode ?? display?.phoneKeyboardMode ?? .closed : .closed
        let changeMode = next != display?.phoneKeyboardMode
        if paneFocused != focused || changeMode {
            keyboardRequest += 1
            systemKeyboardPresented = false
        }
        paneFocused = focused
        self.usesSharedKeyboard = usesSharedKeyboard
        sharedKeyboardMode = sharedMode
        display?.phoneKeyboardMode = next
        guard ready else { return }
        var script = "peerTerminal.setPaneFocused(\(focused), \(usesSharedKeyboard))"
        if changeMode, focused, enabled, pageVisible, display?.inputDraft == nil {
            script += "; " + phoneKeyboardPresentationScript()
        }
        webView.evaluateJavaScript(script)
    }

    func updateKeyboardGeometry() {
        guard valid, ready, let window = webView.window, !webView.bounds.isEmpty else { return }
        let bounds = webView.bounds
        let height = min(bounds.height, display?.keyboardControlsHeight ?? 57)
        let keyboard = CGRect(x: bounds.minX, y: bounds.maxY - height, width: bounds.width, height: height)
        let safe = TerminalKeyboardInsets.inWindow(window, keyboard: webView.convert(keyboard, to: window))
        // A full-width renderer can stop at the safe area. A pane narrower than
        // that selects a keyboard layout that actually fits its own viewport.
        let width = bounds.width < window.safeAreaLayoutGuide.layoutFrame.width - 1 ? bounds.width : window.bounds.width
        let values = [width, window.bounds.height, safe.left, safe.right, safe.bottom]
        let device = KeyboardLayoutDisplay(window: window, availableHeight: bounds.height)
        if let geometry = keyboardGeometry, geometry.dimensions == values, geometry.display == device { return }
        keyboardGeometry = (values, device)
        webView.callAsyncJavaScript("peerTerminal.setKeyboardGeometry(...dimensions, isPad, display)",
                                    arguments: ["dimensions": values.map { Double($0) }, "isPad": device.isPad, "display": device.json],
                                    in: nil, in: .page, completionHandler: nil)
    }

    func setKeyboardVisible(_ visible: Bool) {
        guard valid else { return }
        keyboardVisible = visible
        if visible, paneFocused, display?.phoneKeyboardMode == .system, display?.inputDraft == nil {
            systemKeyboardPresented = true
            systemKeyboardDismissal = nil
        }
        if ready { webView.evaluateJavaScript("peerTerminal.setKeyboardVisible(\(visible))") }
    }

    func systemKeyboardWillHide() {
        // The offscreen frame can arrive before the hide notification.
        systemKeyboardDismissal = systemKeyboardPresented && acceptsPaste && paneFocused && display?.inputDraft == nil &&
            display?.phoneKeyboardMode == .system ? keyboardRequest : nil
        setKeyboardVisible(false)
    }

    func systemKeyboardDidHide() {
        defer { systemKeyboardDismissal = nil }
        guard systemKeyboardDismissal == keyboardRequest, !keyboardVisible, acceptsPaste, paneFocused,
              display?.inputDraft == nil, display?.phoneKeyboardMode == .system else { return }
        systemKeyboardPresented = false
        display?.phoneKeyboardMode = .closed
        linkHandler?.keyboardModeChanged?(.closed)
        webView.evaluateJavaScript(phoneKeyboardPresentationScript())
    }

    private func phoneKeyboardPresentationScript(resuming: Bool = false) -> String {
        let mode = display?.phoneKeyboardMode ?? .closed
        // Keep physical keystrokes going to xterm without presenting a software
        // keyboard when the terminal opens with a hardware keyboard attached.
        let hardware = mode == .closed && GCKeyboard.coalesced != nil
        if mode != .closed || hardware { webView.becomeFirstResponder() }
        return "peerTerminal.restorePhoneKeyboard('\(mode.rawValue)', \(hardware), \(resuming))"
    }

    func closePhoneKeyboard() {
        guard valid, ready else { return }
        webView.evaluateJavaScript("peerTerminal.setDraftOpen(false); peerTerminal.restorePhoneKeyboard('closed', false)")
    }

    func setPageVisible(_ visible: Bool) {
        guard valid, pageVisible != visible else { return }
        pageVisible = visible
        if !visible { display?.cancelImagePaste() }
        if ready { applyURLHandler() }
        guard ready && enabled else { return }
        if visible {
            // Let UIKit finish presenting the terminal before activating WebKit's editor.
            DispatchQueue.main.async { [weak self] in self?.restoreVisiblePhoneKeyboard() }
        } else {
            webView.evaluateJavaScript("peerTerminal.hideKeyboard()")
        }
    }

    func restoreVisiblePhoneKeyboard() {
        guard valid, ready, enabled, pageVisible, display?.inputDraft == nil, webView.window != nil else { return }
        // The split can acquire a mode before its WKWebView appears. Apply that mode
        // even if this local renderer has not presented its keyboard yet.
        webView.evaluateJavaScript(phoneKeyboardPresentationScript(resuming: display?.phoneKeyboardMode == .closed))
    }

    private func openInputDraft(_ kind: TerminalDraftRequest.Kind, systemKeyboard: Bool) {
        guard valid, ready, enabled, pageVisible, !isHost, webView.window != nil,
              let display, display.inputDraft == nil else { return }
        // UIKit may finish hiding xterm's keyboard after the draft takes focus.
        // Only a keyboard shown for this editor can later dismiss its mode.
        systemKeyboardPresented = false
        keyboardRequest += 1
        if !systemKeyboard && display.phoneKeyboardMode == .system {
            display.phoneKeyboardMode = .closed
            linkHandler?.keyboardModeChanged?(.closed)
        }
        display.cancelImagePaste()
        display.inputDraft = TerminalDraftRequest(revision: display.revision, kind: kind)
        webView.evaluateJavaScript("peerTerminal.setDraftOpen(true)")
    }

    func closeDraftEditor() {
        guard valid, ready, display?.inputDraft == nil else { return }
        let request = keyboardRequest
        webView.evaluateJavaScript("peerTerminal.setDraftOpen(false)") { [weak self] _, _ in
            // SwiftUI can still be dismantling the draft's first responder when its binding clears.
            guard let self, valid, ready, enabled, pageVisible, paneFocused, keyboardRequest == request,
                  display?.inputDraft == nil, webView.window != nil else { return }
            webView.evaluateJavaScript(phoneKeyboardPresentationScript(resuming: true))
        }
    }

    func prepareDraftPaste(_ text: String) async -> Data? {
        guard valid, ready, enabled, pageVisible, !isHost else { return nil }
        let result = try? await webView.callAsyncJavaScript("return peerTerminal.prepareDraftPaste(text)",
            arguments: ["text": text], in: nil, contentWorld: .page)
        guard valid, enabled, pageVisible, let paste = result as? String, !paste.isEmpty else { return nil }
        return Data(paste.utf8)
    }
    #endif

    func drain() {
        guard valid, ready, !writing, let update = display?.nextUpdate() else { return }
        let script: String
        let args: [String: Any]
        let outputByteCount: Int
        switch update {
        case let .output(batch):
            script = "return await peerTerminal.write(bytes)"
            args = ["bytes": batch.base64EncodedString()]
            outputByteCount = batch.count
        case let .grid(cols, rows, sharedViewport):
            script = "peerTerminal.setGrid(cols, rows, sharedViewport); return true"
            args = ["cols": cols as Any? ?? NSNull(), "rows": rows as Any? ?? NSNull(), "sharedViewport": sharedViewport]
            outputByteCount = 0
        case let .snapshot(completion):
            writing = true
            webView.evaluateJavaScript("peerTerminal.serialize()") { [weak self] value, error in
                if let self, self.valid, error == nil, let state = value as? String, state.utf8.count <= 512_000 {
                    completion(.success(Data(state.utf8)))
                } else {
                    completion(.failure(TerminalSnapshotError.unavailable))
                }
                self?.writing = false
                self?.drain()
            }
            return
        }
        writing = true
        webView.callAsyncJavaScript(script, arguments: args, in: nil, in: .page) { [weak self] result in
            guard let self, self.valid else { return }
            if case .failure = result { self.reportFailure() }
            else {
                if outputByteCount > 0 { self.display?.didConsumeOutput(outputByteCount) }
                self.writing = false
                self.drain()
            }
        }
    }

    func invalidate() {
        valid = false
        inlineImagesObservation = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "terminalEvents")
    }

    private func reportFailure() {
        guard valid else { return }
        invalidate()
        display?.fail(L("terminal.load.failed"))
    }
}

/// Mount on the terminal pane, never on its tab or preview. A brief pass
/// through a tab while switching, or an inactive window, doesn't count.
@MainActor
private struct TerminalCompletionReader: ViewModifier {
    private let completion: TerminalCompletion?
    private let markViewed: (TerminalCompletion) -> Void
    #if os(macOS)
    @Environment(\.appearsActive) private var active

    init(terminal: LocalTerminalSession, selected: Bool) {
        completion = selected && terminal.programStatus == .done && !terminal.completionViewed
            ? TerminalCompletion(tabID: terminal.id, startedAt: terminal.statusStartedAt) : nil
        markViewed = { result in
            if let start = result.startedAt { terminal.markCompletionViewed(startedAt: start) }
        }
    }
    #else
    @Environment(\.scenePhase) private var scenePhase
    private var active: Bool { scenePhase == .active }
    #endif

    init(model: SessionModel, visible: RemoteTerminalAttachment?) {
        if let visible, visible.state == .active, visible.display.renderError == nil,
           let tab = model.remoteTerminalTabs.first(where: { $0.id == visible.tabID }),
           !model.viewedTerminalCompletions.contains(tab) {
            completion = tab.completion
        } else {
            completion = nil
        }
        markViewed = { result in
            guard visible?.state == .active, visible?.tabID == result.tabID,
                  model.remoteTerminalTabs.contains(where: { $0.completion == result }) else { return }
            model.viewedTerminalCompletions.markViewed(result)
        }
    }

    func body(content: Content) -> some View {
        let visible = active ? completion : nil
        return content.task(id: visible) {
            guard let visible else { return }
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard !Task.isCancelled else { return }
            markViewed(visible)
        }
    }
}

#if os(macOS)
@MainActor
private struct TerminalWebView: NSViewRepresentable {
    let display: TerminalDisplay
    let isSelected: Bool
    var running = false
    var onInput: ((Data) -> Void)? = nil
    var onRemoteResize: ((Int, Int, Int, Int) -> Void)? = nil
    var onFailure: (() -> Void)? = nil
    var onOpenURL: ((URL) -> Void)? = nil
    var fileLinks: TerminalFileLinks? = nil
    var imagePasteSession: SessionModel? = nil

    func makeCoordinator() -> TerminalLinkHandler { TerminalLinkHandler() }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let renderer = display.surface.webView
        renderer.removeFromSuperview()
        renderer.frame = container.bounds
        renderer.autoresizingMask = [.width, .height]
        container.addSubview(renderer)
        if let onInput { display.onInput = onInput }
        if let onRemoteResize { display.onRemoteResize = onRemoteResize }
        if let onFailure { display.onFailure = onFailure }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        // A retiring SwiftUI tree may still update after the renderer moved to another window.
        guard display.surface.webView.superview === container else { return }
        context.coordinator.openURL = onOpenURL
        context.coordinator.fileLinks = fileLinks
        display.surface.setURLHandler(context.coordinator)
        display.surface.setPresentation(running: running, selected: isSelected, imagePasteSession: imagePasteSession)
    }
}

@MainActor
struct ShellTerminalPane: View {
    @ObservedObject private var terminal: LocalTerminalSession
    @ObservedObject private var display: TerminalDisplay
    private let isSelected: Bool

    init(terminal: LocalTerminalSession, isSelected: Bool = true) {
        self.terminal = terminal
        display = terminal.display
        self.isSelected = isSelected
    }

    var body: some View {
        VStack(spacing: 0) {
            if let error = display.renderError {
                Text(error).font(.callout).padding(8)
            } else if case let .closed(reason) = terminal.state {
                Text(TerminalFrame.localizedEndReason(reason)).font(.callout).padding(8)
            }
            TerminalWebView(display: display, isSelected: isSelected)
                .id(display.revision)
                .modifier(TerminalImagePasteFeedback(display: display))
        }
        .modifier(TerminalCompletionReader(terminal: terminal, selected: isSelected && display.renderError == nil))
    }
}

@MainActor
struct RemoteTerminalPane: View {
    @ObservedObject private var model: SessionModel
    @ObservedObject private var attachment: RemoteTerminalAttachment
    @ObservedObject private var display: TerminalDisplay
    private let isSelected: Bool

    let showsTabBar: Bool
    @ObservedObject private var browser: BrowserTunnelSession
    @ObservedObject private var files: FileTransferSession
    @State private var fileLocation: SharedFolderLocation?
    let onOpenFile: ((SharedFolderLocation) -> Void)?
    let onOpenURL: ((URL) -> Void)?

    init(model: SessionModel, attachment: RemoteTerminalAttachment? = nil, isSelected: Bool = true, showsTabBar: Bool = true, onOpenURL: ((URL) -> Void)? = nil,
         onOpenFile: ((SharedFolderLocation) -> Void)? = nil) {
        self.onOpenFile = onOpenFile
        self.browser = model.browser
        self.files = model.files
        self.onOpenURL = onOpenURL
        self.model = model
        let stream = attachment ?? model.primaryTerminal
        self.attachment = stream
        display = stream.display
        self.isSelected = isSelected
        self.showsTabBar = showsTabBar
    }

    var body: some View {
        VStack(spacing: 0) {
            RemoteTerminalHeader(model: model, state: attachment.state, visibleRevision: isSelected ? display.revision : nil,
                                 renderError: display.renderError, showsTabBar: showsTabBar)
            TerminalWebView(
                display: display,
                isSelected: isSelected,
                running: attachment.state == .active && model.remoteTerminalInputAllowed,
                onInput: { [weak model, weak attachment] bytes in
                    if let attachment { model?.sendTerminalInput(bytes, to: attachment) }
                },
                onRemoteResize: { [weak attachment] columns, rows, stableColumns, stableRows in
                    attachment?.resize(columns: columns, rows: rows, stableColumns: stableColumns, stableRows: stableRows)
                },
                onFailure: { [weak attachment] in
                    guard let attachment else { return }
                    attachment.detach()
                    attachment.state = .closed(attachment.display.renderError ?? L("control.remote.ended"))
                },
                onOpenURL: browser.allowed ? onOpenURL : nil,
                fileLinks: TerminalFileLinks(files: files, onOpen: onOpenFile ?? { fileLocation = $0 }),
                imagePasteSession: model
            )
            .id(display.revision)
            .modifier(TerminalImagePasteFeedback(display: display))
            .overlay(alignment: .topTrailing) {
                if attachment.canFitToThisDevice {
                    Button("terminal.fit.to.device", systemImage: "arrow.up.left.and.arrow.down.right") {
                        attachment.fitToThisDevice()
                    }
                    .controlSize(.small)
                    .padding(8)
                    .accessibilityIdentifier("terminal.fitToDevice")
                } else if TerminalViewOnlyChip.isShown(state: attachment.state, inputAllowed: model.remoteTerminalInputAllowed) {
                    TerminalViewOnlyChip().padding(8)
                }
            }
        }
        .modifier(TerminalCompletionReader(model: model, visible: isSelected && fileLocation == nil ? attachment : nil))
        .sheet(item: $fileLocation) { RemoteFileBrowser(model: model, opening: $0) }
    }
}
#else
@MainActor
private struct TerminalWebView: UIViewControllerRepresentable {
    let model: SessionModel
    let display: TerminalDisplay
    let inputEnabled: Bool
    let appearance: TerminalAppearance
    let keyboardPresentationID: UUID
    var onOpenURL: ((URL) -> Void)?
    var fileLinks: TerminalFileLinks?
    var paneFocused = true
    var sharedKeyboardMode: TerminalPhoneKeyboardMode?
    var usesSharedKeyboard = false
    var onKeyboardModeChange: ((TerminalPhoneKeyboardMode) -> Void)?
    @Environment(\.splitKeyboardHeight) private var splitKeyboardHeight
    @Environment(\.activeKeyboardLayout) private var activeKeyboardLayout
    @AppStorage(TerminalKeyboardPreferences.portraitFullKey) private var portraitFull = false
    @AppStorage(TerminalKeyboardPreferences.landscapeFullKey) private var landscapeFull = false
    @AppStorage(TerminalKeyboardPreferences.Scope.terminal.repeatDelayTenthsKey)
    private var repeatDelayTenths = TerminalKeyboardPreferences.defaultRepeatDelayTenths
    final class Controller: UIViewController {
        let surface: TerminalSurface
        var splitKeyboardHeight: CGFloat = 0 {
            didSet {
                if splitKeyboardHeight != oldValue { updateViewport() }
            }
        }

        init(surface: TerminalSurface) {
            self.surface = surface
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func loadView() {
            // A live shell can outlast its presentation. Each controller owns
            // its container while the same renderer moves between them.
            let container = UIView()
            let renderer = surface.webView
            container.addSubview(renderer)
            renderer.translatesAutoresizingMaskIntoConstraints = false
            // The IME may belong to the overlaid draft rather than to WebKit.
            // Its guide excludes only the part still covering this container.
            container.keyboardLayoutGuide.usesBottomSafeArea = false
            NSLayoutConstraint.activate([
                renderer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                renderer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                renderer.topAnchor.constraint(equalTo: container.topAnchor),
                renderer.bottomAnchor.constraint(equalTo: container.keyboardLayoutGuide.topAnchor)
            ])
            view = container
        }

        private var hostsRenderer: Bool { isViewLoaded && surface.webView.superview === view }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateViewport()
        }

        private func updateViewport() {
            if hostsRenderer, let window = view.window {
                let bottom = view.convert(view.bounds, to: window).maxY + splitKeyboardHeight
                let safeBottom = window.safeAreaLayoutGuide.layoutFrame.maxY
                surface.updateUnobscuredViewport(height: view.bounds.height + splitKeyboardHeight,
                                                 bottomInset: max(0, bottom - safeBottom))
                surface.updateKeyboardGeometry()
            }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            let center = NotificationCenter.default
            for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification,
                         UIResponder.keyboardDidHideNotification] {
                center.addObserver(self, selector: #selector(keyboardChanged(_:)), name: name, object: nil)
            }
        }

        @objc private func keyboardChanged(_ notification: Notification) {
            guard hostsRenderer, let window = viewIfLoaded?.window, let screen = window.windowScene?.screen else { return }
            if let sourceScreen = notification.object as? UIScreen, sourceScreen !== screen { return }
            let frame = notification.keyboardEndFrame(in: window)
            // Undocking an iPad keyboard sends hide notifications with its visible floating frame.
            if let frame, !window.bounds.intersection(frame).isEmpty {
                surface.setKeyboardVisible(true)
            } else if notification.name == UIResponder.keyboardWillHideNotification {
                surface.systemKeyboardWillHide()
            } else if notification.name == UIResponder.keyboardDidHideNotification {
                surface.systemKeyboardDidHide()
            } else if frame != nil {
                surface.setKeyboardVisible(false)
            }
        }

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            if hostsRenderer { surface.setPageVisible(true) }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if hostsRenderer { surface.setPageVisible(false) }
        }
    }

    func makeCoordinator() -> TerminalLinkHandler { TerminalLinkHandler() }

    func makeUIViewController(context: Context) -> Controller {
        display.beginKeyboardPresentation(keyboardPresentationID)
        display.imagePasteSession = model
        let attachment = model.terminalAttachment(for: display)
        display.onInput = { [weak model, weak attachment] bytes in
            if let attachment { model?.sendTerminalInput(bytes, to: attachment) }
        }
        display.onSwitchTab = { [weak model, weak attachment] forward in
            if let attachment { model?.selectAdjacentRemoteTerminalTab(forward: forward, in: attachment) }
        }
        display.onRemoteResize = { [weak attachment] columns, rows, stableColumns, stableRows in
            attachment?.resize(columns: columns, rows: rows, stableColumns: stableColumns, stableRows: stableRows)
        }
        display.onFailure = { [weak model, weak attachment] in
            guard let model, let attachment else { return }
            if model.secondaryTerminal != nil {
                // A renderer can fail independently while the other shell is still live.
                attachment.detach()
                attachment.state = .closed(attachment.display.renderError ?? L("control.remote.ended"))
            } else if attachment === model.primaryTerminal {
                model.closeTerminal()
            }
        }
        return Controller(surface: display.surface)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        // A previous SwiftUI page may still observe the same live shell after
        // the renderer moves. Only its current presenter owns focus and mode.
        guard display.keyboardPresentationID == keyboardPresentationID else { return }
        context.coordinator.openURL = onOpenURL
        context.coordinator.fileLinks = fileLinks
        context.coordinator.keyboardModeChanged = onKeyboardModeChange
        controller.splitKeyboardHeight = splitKeyboardHeight
        controller.surface.setURLHandler(context.coordinator)
        controller.surface.setAppearance(appearance)
        controller.surface.setPanePresentation(focused: paneFocused, sharedMode: sharedKeyboardMode,
                                               usesSharedKeyboard: usesSharedKeyboard, reportsViewport:
            !paneFocused && model.remoteTerminalInputAllowed && model.terminalAttachment(for: display)?.state == .active)
        controller.surface.setActive(inputEnabled)
        controller.surface.setKeyboardLayout(activeKeyboardLayout)
        controller.surface.setCustomKeyboardPreferences(
            portraitFull: portraitFull, landscapeFull: landscapeFull,
            repeatDelayMilliseconds: TerminalKeyboardPreferences.repeatDelayMilliseconds(forTenths: repeatDelayTenths)
        )
    }
}
#endif

#if os(macOS)
@MainActor
private struct RemoteTerminalHeader: View {
    @ObservedObject var model: SessionModel
    let state: TerminalState
    let visibleRevision: UUID?
    let renderError: String?
    let showsTabBar: Bool

    private var hasCatalog: Bool {
        model.remoteTerminalTabsAvailable
    }

    var body: some View {
        if showsTabBar && hasCatalog && !model.remoteTerminalTabs.isEmpty {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(model.remoteTerminalTabs) { tab in
                        let isSelected = tab.id == model.selectedRemoteTerminalTabID
                        let viewed = model.viewedTerminalCompletions.contains(tab)
                        Button { model.selectRemoteTerminalTab(tab.id) } label: {
                            HStack(spacing: 5) {
                                Text("\(tab.number)  \(tab.title)")
                                if let status = tab.status {
                                    TerminalStatusLine(status: status, startedAt: tab.statusStartedAt, viewed: viewed) {
                                        $0.label()
                                    }
                                }
                            }
                                .font(.callout.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? JIKAStyle.accent : JIKAStyle.muted)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    isSelected ? JIKAStyle.accent.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: [L(.terminalTabNumberTitle(tab.number, tab.title)),
                                                            tab.status?.accessibleLabel(viewed: viewed)].compactMap { $0 }.joined(separator: ", ")))
                        .accessibilityValue(tab.elapsedAccessibilityValue)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("terminal.shared.title")
        }

        if let renderError {
            Text(renderError).font(.callout).padding(8)
        } else {
            switch state {
            case .opening:
                if let visibleRevision {
                    ShellConnectionProgress().id(visibleRevision)
                }
            case .closed(let reason): Text(reason).font(.callout).padding(8)
            case .idle, .active:
                if hasCatalog && model.remoteTerminalTabs.isEmpty {
                    Text("terminal.remote.sessions.empty").font(.callout).padding(8)
                }
            }
        }
    }
}

private struct ShellConnectionProgress: View {
    @State private var isVisible = false

    var body: some View {
        VStack(spacing: 0) {
            if isVisible { ProgressView("terminal.shell.connecting").padding(8) }
        }
        .task {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            isVisible = true
        }
    }
}
#endif

/// Says why typing does nothing on a terminal that the host lets this device watch but not control.
struct TerminalViewOnlyChip: View {
    nonisolated static func isShown(state: TerminalState, inputAllowed: Bool) -> Bool {
        state == .active && !inputAllowed
    }

    var body: some View {
        Label("control.view.only", systemImage: "eye")
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("terminal.viewOnly")
    }
}

@MainActor
struct TerminalLaunchButton: View {
    @ObservedObject var model: SessionModel
    let showTerminal: () -> Void

    @discardableResult
    static func open(_ model: SessionModel) -> Bool {
        guard model.remoteTerminalAllowed, model.terminalChannelReady else { return false }
        GuestDiagnostics.record("viewer.terminal.tapped")
        switch model.terminalState {
        case .idle, .closed: model.openTerminal(columns: 80, rows: 24)
        case .opening, .active: break
        }
        return true
    }

    var body: some View {
        Button("terminal.open", systemImage: "terminal") {
            if Self.open(model) { showTerminal() }
        }
        .disabled(!model.terminalChannelReady || !model.remoteTerminalAllowed)
        .accessibilityIdentifier("peer.terminal.open")
    }
}

#if os(iOS)
@MainActor
struct PhoneTerminalPane: View {
    private enum MenuPage: Equatable {
        case main, settings, pasteHistory(UUID)
    }

    @ObservedObject var model: SessionModel
    @ObservedObject var display: TerminalDisplay
    @ObservedObject var attachment: RemoteTerminalAttachment
    let paneFocused: Bool
    private let tabOverviewVisible: Bool
    @ObservedObject private var files: FileTransferSession
    var peerName: String? = nil
    var onReturn: (() -> Void)? = nil
    var onOpenURL: ((URL) -> Void)? = nil
    var sharedKeyboardMode: TerminalPhoneKeyboardMode?
    var usesSharedKeyboard: Bool
    var onKeyboardModeChange: ((TerminalPhoneKeyboardMode) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.viewerCameraEdge) private var cameraEdge
    @State private var showsMenu = false
    @State private var menuPresentationID = UUID()
    @State private var keyboardPresentationID = UUID()
    @State private var showsAccessorySettings = false
    @State private var fileLocation: SharedFolderLocation?
    @State private var menuPage: MenuPage = .main
    @ObservedObject private var profiles = TerminalProfileStore.shared
    @AppStorage("terminal.appearance.followHostColors") private var followHostColors = true
    @AppStorage("terminal.appearance.overrideFontSize") private var overrideFontSize =
        UserDefaults.standard.object(forKey: "terminal.appearance.fontSize") != nil

    init(model: SessionModel, attachment: RemoteTerminalAttachment, paneFocused: Bool,
         tabOverviewVisible: Bool = false, peerName: String? = nil,
         onReturn: (() -> Void)? = nil, onOpenURL: ((URL) -> Void)? = nil,
         sharedKeyboardMode: TerminalPhoneKeyboardMode? = nil, usesSharedKeyboard: Bool = false,
         onKeyboardModeChange: ((TerminalPhoneKeyboardMode) -> Void)? = nil) {
        self.model = model
        self.attachment = attachment
        self.display = attachment.display
        self.paneFocused = paneFocused
        self.tabOverviewVisible = tabOverviewVisible
        self.files = model.files
        self.peerName = peerName
        self.onReturn = onReturn
        self.onOpenURL = onOpenURL
        self.sharedKeyboardMode = sharedKeyboardMode
        self.usesSharedKeyboard = usesSharedKeyboard
        self.onKeyboardModeChange = onKeyboardModeChange
    }

    private var canReadResult: Bool {
        paneFocused && !tabOverviewVisible && !showsMenu && fileLocation == nil && display.inputDraft == nil
    }

    private var appearance: TerminalAppearance {
        guard var host = attachment.appearance else { return profiles.profile }
        if overrideFontSize { host.fontSize = profiles.profile.fontSize }
        if !followHostColors { host.copyColors(from: profiles.profile) }
        return host
    }

    var body: some View {
        VStack(spacing: 0) {
            TerminalWebView(model: model, display: display,
                            inputEnabled: paneFocused && attachment.state == .active && model.remoteTerminalInputAllowed,
                            appearance: appearance, keyboardPresentationID: keyboardPresentationID,
                            onOpenURL: onOpenURL, fileLinks: TerminalFileLinks(files: files) { fileLocation = $0 },
                            paneFocused: paneFocused,
                            sharedKeyboardMode: sharedKeyboardMode, usesSharedKeyboard: usesSharedKeyboard,
                            onKeyboardModeChange: onKeyboardModeChange)
                .id(display.revision)
                .allowsHitTesting(display.inputDraft == nil)
                .overlay(alignment: .topLeading) {
                    if !usesSharedKeyboard, canPaste, let frame = display.pasteKeyFrame {
                        RemotePasteKey(width: frame.width, height: frame.height, id: "terminal.accessory.paste", webDrawsKeyFace: true,
                                       onPasteImage: imagePasteHandler(inMenu: false)) {
                            [revision = display.revision] text in
                            guard canPaste, !showsMenu else { return false }
                            return display.paste(text, into: revision)
                        }
                        .id(display.revision)
                        .offset(x: frame.minX, y: frame.minY)
                    }
                }
                .overlay { terminalStatus.environment(\.colorScheme, .dark) }
                .modifier(TerminalImagePasteFeedback(display: display))
                .overlay {
                    if paneFocused {
                        GeometryReader { area in
                            MovableViewerMenuButton(label: "keyboard.menu", identifier: "terminal.tabs.menu",
                                                    avoidsDisplayOcclusions: !cameraEdge.isEmpty, open: openMenu) { button in
                                button.popover(isPresented: $showsMenu) { menu }
                            }
                            .frame(height: max(ViewerMenuPlacement.targetSize, area.size.height - display.keyboardControlsHeight))
                            .environment(\.colorScheme, .dark)
                        }
                    }
                }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .environment(\.layoutDirection, .leftToRight)
        .background(Color(terminalHex: appearance.background).ignoresSafeArea())
        .modifier(TerminalCompletionReader(model: model, visible: canReadResult ? attachment : nil))
        .fullScreenCover(item: $fileLocation) { RemoteFileBrowser(model: model, opening: $0) }
        .accessibilityHidden(display.inputDraft != nil)
        .overlay {
            if let request = display.inputDraft {
                inputEditor(request).id(request.id)
            }
        }
        .onChange(of: display.inputDraft?.id) { _, id in
            if id == nil { display.resumeKeyboardAfterDraft() }
        }
        .onChange(of: paneFocused) { _, focused in
            if !focused {
                showsMenu = false
                display.dismissInputDraft()
            }
        }
        .onDisappear {
            showsMenu = false
            display.dismissInputDraft()
        }
        .onChange(of: display.revision) { _, _ in showsMenu = false }
        .onChange(of: attachment.tabID) { _, _ in display.cancelDictationDraft() }
        .onChange(of: attachment.state == .active && model.remoteTerminalInputAllowed) { _, allowed in
            if !allowed {
                display.cancelDictationDraft()
                if case .pasteHistory = menuPage { showsMenu = false }
            }
        }
        .onChange(of: display.menuRequests) { _, _ in
            if paneFocused { openMenu() }
        }
        .modifier(SessionKeyboardLayout(model.terminalKeyboardLayout))
    }

    @ViewBuilder
    private func inputEditor(_ request: TerminalDraftRequest) -> some View {
        switch request.kind {
        case .dictation(let systemKeyboard):
            VoiceDraftEditor(identifierPrefix: "terminal.dictation", openWithSystemKeyboard: systemKeyboard,
                             terminalClosedRowLayout: display.closedRowLayout,
                             onControlsHeightChange: { mode, height in
                                 display.setDraftKeyboardLayout(mode, height: height, request: request)
                             },
                             onCancel: display.dismissInputDraft,
                             onInsert: { text in
                                 guard paneFocused, let bytes = await display.prepareDictationInput(text, request: request),
                                       attachment.state == .active, model.remoteTerminalInputAllowed,
                                       model.terminalChannelReady, let send = display.onInput else { return false }
                                 send(bytes)
                                 return attachment.state == .active && model.terminalChannelReady
                             })
        case .password:
            PasswordInputEditor(onCancel: display.dismissInputDraft) { text in
                guard paneFocused, display.inputDraft?.id == request.id,
                      model.sendTerminalCredential(text, into: request.revision) else { return false }
                display.dismissInputDraft()
                return true
            }
        }
    }

    private var destinationName: String {
        model.peerDisplayName ?? peerName ?? model.peerFingerprint.flatMap(model.rememberedDisplayName(for:)) ?? "Mac"
    }

    private func openMenu() {
        display.dismissShortcuts()
        menuPresentationID = UUID()
        menuPage = .main
        showsMenu = true
    }

    private var canPaste: Bool {
        paneFocused && attachment.state == .active && model.remoteTerminalInputAllowed &&
            model.terminalChannelReady && display.inputDraft == nil
    }

    private func imagePasteHandler(inMenu: Bool) -> ((Result<Data, Error>) -> Void)? {
        guard canPaste, files.supportsTerminalImages, let target = model.terminalImagePasteTarget(for: display) else { return nil }
        let presentation = menuPresentationID
        return { result in
            guard showsMenu == inMenu, canPaste, model.terminalImagePasteTarget(for: display) == target else { return }
            if inMenu {
                guard menuPresentationID == presentation, menuPage == .main else { return }
                showsMenu = false
            }
            model.pasteTerminalImage(result, into: target)
        }
    }

    var menu: some View {
        let layout: ViewerMenuLayout = switch menuPage {
        case .main: .menu(title: "terminal.title", height: 224 + (attachment.canFitToThisDevice ? 44 : 0) + (canPaste ? ViewerMenuPasteActions.idealHeight : 0))
        case .settings: .menu(title: "terminal.settings.title", height: 460)
        case .pasteHistory: .pasteHistory
        }
        let back = ViewerMenuBackButton(label: "terminal.menu.back",
                                        id: menuPage == .settings ? "terminal.settings.back" : "terminal.menu.back") {
            menuPage = .main
        }
        return ViewerMenuPanel(layout: layout, back: menuPage == .main ? nil : back,
                               closeID: "terminal.menu.close",
                               close: { showsMenu = false }) {
            switch menuPage {
            case .pasteHistory(let revision):
                RemotePasteHistoryList { text in
                    guard showsMenu, menuPage == .pasteHistory(revision), canPaste,
                          display.paste(text, into: revision) else { return }
                    showsMenu = false
                }
            case .settings:
                if model.supportsTerminalAlerts {
                    TerminalAlertToggle(model: model)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    Divider()
                }
                CustomKeyboardSettings(scope: .terminal, session: model.terminalKeyboardLayout)
                Divider()
                ViewerMenuAction("keyboard.accessory.customize", icon: "keyboard", id: "terminal.settings.accessory") {
                    showsAccessorySettings = true
                }
                .sheet(isPresented: $showsAccessorySettings) { TerminalAccessorySettings() }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("terminal.inline.images", isOn: Binding(get: { profiles.inlineImagesEnabled },
                                                                  set: { profiles.setInlineImagesEnabled($0) }))
                        .accessibilityIdentifier("terminal.settings.inlineImages")
                    Text("terminal.inline.images.ios.hint").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
                Text("appearance.title").font(.headline).accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                appearanceSettings()
            case .main:
                ViewerMenuAction("terminal.settings.title", icon: "slider.horizontal.3", id: "terminal.settings") {
                    menuPage = .settings
                }
                if canPaste {
                    ViewerMenuPasteActions(menuID: "terminal.menu",
                                           onPasteImage: imagePasteHandler(inMenu: true)) { [presentation = menuPresentationID, revision = display.revision] text in
                        guard showsMenu, menuPresentationID == presentation, menuPage == .main,
                              canPaste, display.paste(text, into: revision) else { return }
                        RemotePasteHistory.shared.record(text)
                        showsMenu = false
                    } openHistory: {
                        menuPage = .pasteHistory(display.revision)
                    }
                }
                if attachment.canFitToThisDevice {
                    ViewerMenuAction("terminal.fit.to.device", icon: "arrow.up.left.and.arrow.down.right",
                                     id: "terminal.fitToDevice") {
                        attachment.fitToThisDevice()
                        showsMenu = false
                    }
                }
                Divider()
                connectionSummary
                Divider()
                ViewerMenuAction("terminal.connection.back", icon: "chevron.backward", id: "terminal.menu.return") {
                    showsMenu = false
                    if let onReturn { onReturn() } else { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var terminalStatus: some View {
        if let error = display.renderError {
            statusMessage(error)
        } else {
            switch attachment.state {
            case .opening:
                ProgressView("terminal.shell.connecting")
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .allowsHitTesting(false)
            case .closed(let reason): statusMessage(reason)
            case .idle, .active: EmptyView()
            }
        }
    }

    private func statusMessage(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
    }

    private func appearanceSettings() -> TerminalAppearanceSettings {
        TerminalAppearanceSettings(
            appearance: appearance,
            fontSize: Binding(get: { appearance.fontSize }, set: { size in
                var profile = profiles.profile
                profile.fontSize = size
                profiles.save(profile)
                overrideFontSize = true
            }),
            foreground: colorSelection(\.foreground),
            background: colorSelection(\.background),
            theme: Binding(get: { appearance.theme }, set: { theme in
                var profile = profiles.profile
                profile.selectTheme(theme)
                profiles.save(profile)
                followHostColors = false
            }),
            hostAvailable: attachment.appearance != nil,
            followHostColors: $followHostColors,
            followHostFontSize: Binding(get: { !overrideFontSize }, set: { overrideFontSize = !$0 }),
            reset: {
                profiles.save(.standard)
                overrideFontSize = false
                followHostColors = true
            }
        )
    }

    private var connectionSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("connection.destination") {
                Text(verbatim: destinationName)
            }
            .accessibilityIdentifier("terminal.settings.peer")
            LabeledContent("statistics.round.trip.time") {
                if model.phase == .connected {
                    ConnectionLatencyLabel(transport: model.transport)
                } else {
                    Text(verbatim: "—")
                }
            }
            .accessibilityIdentifier("terminal.settings.latency")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func colorSelection(_ keyPath: WritableKeyPath<TerminalAppearance, String>) -> Binding<Color> {
        Binding(get: { Color(terminalHex: appearance[keyPath: keyPath]) }, set: { color in
            guard let hex = color.terminalHex else { return }
            var profile = profiles.profile
            profile[keyPath: keyPath] = hex
            profiles.save(profile)
            followHostColors = false
        })
    }

}

@MainActor
struct TerminalTabCloseButton: View {
    let tab: TerminalTabInfo
    let height: CGFloat
    let close: () -> Void
    @State private var confirming = false

    var body: some View {
        Button { confirming = true } label: {
            Image(systemName: "xmark")
                .font(.footnote.weight(.semibold))
                .frame(width: 44, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L(.terminalTabCloseNumberTitle(tab.number, tab.title)))
        .accessibilityIdentifier("terminal.tabs.close." + tab.id.uuidString)
        .alert(L(.terminalTabCloseConfirm(tab.number, tab.title)), isPresented: $confirming) {
            Button("action.cancel", role: .cancel) {}
                .accessibilityIdentifier("terminal.tabs.close.cancel")
            Button("terminal.tab.close", role: .destructive, action: close)
                .accessibilityIdentifier("terminal.tabs.close.confirm")
        } message: {
            Text("terminal.remote.tab.close.warning")
        }
    }
}

@MainActor
private struct TerminalAppearanceSettings: View {
    let appearance: TerminalAppearance
    @Binding var fontSize: Int
    @Binding var foreground: Color
    @Binding var background: Color
    @Binding var theme: TerminalTheme
    let hostAvailable: Bool
    @Binding var followHostColors: Bool
    @Binding var followHostFontSize: Bool
    let reset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sample
                .padding(.vertical, 10)
            if hostAvailable {
                Toggle("terminal.font.match.mac", isOn: $followHostFontSize)
                    .accessibilityIdentifier("terminal.settings.host-font")
            }
            Stepper(value: $fontSize, in: TerminalAppearance.fontSizeRange) {
                HStack {
                    Text("terminal.text.size")
                    Spacer(minLength: 4)
                    Text(verbatim: String(appearance.fontSize))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("terminal.text.size")
                .accessibilityValue(Text(verbatim: String(appearance.fontSize)))
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("terminal.settings.font-size")
            Divider()
            if hostAvailable {
                Toggle("terminal.colors.match.mac", isOn: $followHostColors)
                    .accessibilityIdentifier("terminal.settings.host-colors")
            }
            Picker("terminal.theme", selection: $theme) {
                ForEach(TerminalTheme.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .disabled(hostAvailable && followHostColors)
            ColorPicker("terminal.text.color", selection: $foreground, supportsOpacity: false)
                .frame(minHeight: 44)
                .accessibilityIdentifier("terminal.settings.foreground")
                .disabled(hostAvailable && followHostColors)
            Divider()
            ColorPicker("terminal.background.color", selection: $background, supportsOpacity: false)
                .frame(minHeight: 44)
                .accessibilityIdentifier("terminal.settings.background")
                .disabled(hostAvailable && followHostColors)
            Divider()
            Button("settings.restore.defaults", action: reset)
                .frame(minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("terminal.settings.reset")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }

    private var sample: some View {
        Text(verbatim: "~ % echo JIKA\nJIKA")
            .font(.custom(appearance.fontFamily.title, fixedSize: CGFloat(appearance.fontSize)))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(background, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.15))
            }
            .accessibilityLabel("terminal.colors.preview")
    }
}

private extension Color {
    @MainActor
    var terminalHex: String? {
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let color = UIColor(self).cgColor.converted(to: sRGB, intent: .relativeColorimetric, options: nil),
              let components = color.components, components.count >= 3 else { return nil }
        func channel(_ value: CGFloat) -> Int {
            Int((min(1, max(0, value)) * 255).rounded())
        }
        return String(format: "#%02x%02x%02x", channel(components[0]), channel(components[1]), channel(components[2]))
    }

}
#endif

extension Color {
    init(terminalHex hex: String) {
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(.sRGB, red: Double((rgb >> 16) & 0xff) / 255,
                  green: Double((rgb >> 8) & 0xff) / 255, blue: Double(rgb & 0xff) / 255)
    }
}
