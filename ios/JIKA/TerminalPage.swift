import SwiftUI

@MainActor
struct TerminalPage: View {
    private enum RightPane { case terminal, browser(RemoteBrowserTabs) }
    private enum Focus { case left, right }

    @ObservedObject private var model: SessionModel
    @ObservedObject private var browser: BrowserTunnelSession
    private let peerName: String?
    private let onReturn: (() -> Void)?
    private let onOpenURL: ((URL) -> Void)?
    private let presentation: PeerPresentationRequest?
    private let closePresentation: (PeerPresentationRequest) -> Void
    @State private var canSplit = false
    @State private var requestedBrowser: RemoteBrowserTabs?
    @State private var right: RightPane?
    @State private var focus: Focus = .left
    @State private var focusBeforePresentation: Focus = .left
    @State private var keyboardMode = TerminalPhoneKeyboardMode.closed
    @State private var sharedKeyboardHeight: CGFloat = 0
    @State private var tabError: String?
    @State private var tabNavigation: PhoneTerminalTabNavigation
    @State private var detailViewerID = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appAppearance = JIKAAppearance.system
    @Environment(\.viewerCameraEdge) private var cameraEdge

    init(model: SessionModel, peerName: String? = nil, tabNavigation: PhoneTerminalTabNavigation? = nil,
         onReturn: (() -> Void)? = nil, onOpenURL: ((URL) -> Void)? = nil,
         presentation: PeerPresentationRequest? = nil,
         closePresentation: @escaping (PeerPresentationRequest) -> Void = { _ in }) {
        self.model = model
        _tabNavigation = State(initialValue: tabNavigation ?? PhoneTerminalTabNavigation())
        self.browser = model.browser
        self.peerName = peerName
        self.onReturn = onReturn
        self.onOpenURL = onOpenURL
        self.presentation = presentation
        self.closePresentation = closePresentation
    }

    private var presentationOnly: Bool { presentation != nil && !canSplit }
    private var isSplit: Bool { right != nil || (presentation != nil && canSplit) }
    private var showsTerminalTabs: Bool {
        !presentationOnly && scenePhase != .background && model.terminalChannelReady && model.remoteTerminalAllowed
    }

    var body: some View {
        VStack(spacing: 0) {
            if !presentationOnly {
                PhoneTerminalTabStrip(model: model, selectedTab: focusedTabID,
                                      leftPaneTab: isSplit ? primary.tabID : nil, rightPaneTab: model.secondaryTerminal?.tabID,
                                      select: selectTab, add: createTab,
                                      splitControl: showsSplitControl ? splitMenu : nil, navigation: tabNavigation)
                    .environment(\.colorScheme, .dark)
                if let notice = model.terminalAlertMessage, notice.tab == focusedTabID, let message = notice.message {
                    HStack(spacing: 10) {
                        Image(systemName: "bell.fill").foregroundStyle(JIKAStyle.brandGreen)
                        Text(verbatim: message).font(.callout).lineLimit(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { model.terminalAlertMessage = nil } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 36, height: 36)
                        }
                        .accessibilityLabel("action.close")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .foregroundStyle(JIKAStyle.ink)
                    .background(JIKAStyle.raised)
                    .accessibilityIdentifier("terminal.alerts.message")
                }
            }
            GeometryReader { area in
                sessionArea(availableHeight: area.size.height)
                    .allowsHitTesting(!tabNavigation.showsList)
                    .accessibilityHidden(tabNavigation.showsList)
                    .overlay {
                        if !presentationOnly {
                            let terminal = focusedTerminal ?? primary
                            PhoneTerminalTabOverlay(model: model, display: terminal.display,
                                navigation: tabNavigation, selectedTab: focusedTabID,
                                leftPaneTab: isSplit ? primary.tabID : nil, rightPaneTab: model.secondaryTerminal?.tabID,
                                peerName: model.peerDisplayName ?? peerName ?? "Mac",
                                viewOnly: TerminalViewOnlyChip.isShown(state: terminal.state,
                                                                       inputAllowed: model.remoteTerminalInputAllowed),
                                splitKeyboardHeight: isSplit ? sharedKeyboardHeight : nil,
                                select: selectTab, add: createTab)
                                .environment(\.colorScheme, .dark)
                        }
                    }
            }
        }
        .background {
            // Measure the window before the software keyboard reduces the content height.
            Color.clear
                .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height || $0.size.width >= 600 } action: { wide in
                    canSplit = wide
                    if !wide {
                        closeSplit(keepingFocusedTab: true)
                        if presentation != nil {
                            focus = .right
                            keyboardMode = .closed
                        }
                    }
                }
                .ignoresSafeArea()
        }
        .ignoresSafeArea(.container, edges: .bottom)
        // A single terminal manages its own keyboard. Only the split uses keyboardMode for the shared row.
        .modifier(DockedKeyboardAvoidance(isEnabled: !isSplit || keyboardMode == .system))
        .environment(\.layoutDirection, .leftToRight)
        .preferredColorScheme(appAppearance.colorScheme)
        .immersiveScreenPresentation()
        .onAppear {
            GuestDiagnostics.record("viewer.terminal.visible")
            model.setTerminalTabDetailsVisible(showsTerminalTabs, owner: detailViewerID)
        }
        .onChange(of: showsTerminalTabs) { _, visible in
            model.setTerminalTabDetailsVisible(visible, owner: detailViewerID)
            if !visible { tabNavigation.dismiss() }
        }
        .onChange(of: model.remoteTerminalTabs.isEmpty) { _, empty in
            // The strip is removed with the last shell, so it cannot observe this change.
            if empty { tabNavigation.clear() }
        }
        .onChange(of: presentation?.id) { _, id in
            keyboardMode = .closed
            if id != nil {
                focusBeforePresentation = focus
                focus = .right
            } else {
                requestedBrowser = nil
                focus = right == nil ? .left : focusBeforePresentation
            }
        }
        .onChange(of: focusedTabID) { _, next in
            if let next, model.terminalAlertMessage?.tab != next { model.terminalAlertMessage = nil }
        }
        .onDisappear {
            tabNavigation.dismiss()
            model.setTerminalTabDetailsVisible(false, owner: detailViewerID)
            model.terminalAlertMessage = nil
            keyboardMode = .closed
            closeSplit()
        }
        // Revocation also tears down the child browser immediately. Consume that same
        // permission event here even if SwiftUI coalesces the child's view updates.
        .onReceive(browser.$allowed) { allowed in
            if !allowed, case .browser = right { closeSplit() }
        }
        .onChange(of: model.secondaryTerminal?.tabID) { old, new in
            if new != nil, old == nil, canSplit {
                right = .terminal
                focus = .right
            } else if new == nil, old != nil, case .terminal = right {
                closeSplit()
            }
        }
        .onChange(of: model.remoteTabCreationError) { _, error in
            guard let error else { return }
            if case .terminal = right, model.secondaryTerminal == nil { closeSplit() }
            tabError = error
        }
        .onChange(of: model.remoteTabClosureError) { _, error in
            if let error { tabError = error }
        }
        .alert("terminal.tab.action.failed", isPresented: Binding(
            get: { tabError != nil }, set: { if !$0 { tabError = nil } }
        ), presenting: tabError) { _ in
            Button("action.close", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
        .onChange(of: model.remoteTerminalSplitSupported) { _, allowed in
            if !allowed, case .terminal = right { closeSplit() }
        }
    }

    private func sessionArea(availableHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            let layout = presentationOnly ? AnyLayout(ZStackLayout()) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                terminal(primary, side: .left)
                    .opacity(presentationOnly ? 0 : 1)
                    .allowsHitTesting(!presentationOnly)
                    .accessibilityHidden(presentationOnly)
                if isSplit { Rectangle().fill(JIKAStyle.separator).frame(width: 1) }
                if right != nil || presentation != nil {
                    ZStack {
                        if let right {
                            rightPane(right)
                                .opacity(presentation == nil ? 1 : 0)
                                .allowsHitTesting(presentation == nil)
                                .accessibilityHidden(presentation != nil)
                        }
                        if let presentation {
                            PeerPresentationView(request: presentation, close: { closePresentation(presentation) }) { url in
                                browserPane(url: url, close: { closePresentation(presentation) })
                            }
                            .id(presentation.id)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }
            }
            .environment(\.splitKeyboardHeight, isSplit ? sharedKeyboardHeight : 0)
            .ignoresSafeArea(.container, edges: cameraEdge)
            if isSplit {
                let display = (focusedTerminal ?? primary).display
                let writable = focusedTerminal?.state == .active && model.remoteTerminalInputAllowed
                VStack(spacing: 0) {
                    SplitKeyboardBar(display: display, browser: focusedBrowser, terminalWritable: writable,
                                     visible: keyboardMode == .custom,
                                     maximumHeight: max(1, availableHeight - ViewerMenuPlacement.targetSize),
                                     setMode: setSharedKeyboardMode)
                        .modifier(SessionKeyboardLayout(model.terminalKeyboardLayout))
                    if keyboardMode != .custom {
                        SplitAccessoryBar(display: display, browser: focusedBrowser, terminalWritable: writable,
                                          mode: keyboardMode, setMode: setSharedKeyboardMode)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sharedKeyboardHeight = $0 }
                .ignoresSafeArea(.container, edges: cameraEdge)
            }
        }
    }

    private var primary: RemoteTerminalAttachment { model.primaryTerminal }

    private var focusedTerminal: RemoteTerminalAttachment? {
        if focus == .left { return primary }
        if presentation == nil, case .terminal = right { return model.secondaryTerminal }
        return nil
    }

    private var focusedBrowser: RemoteBrowserTabs? {
        if focus == .right, presentation != nil { return requestedBrowser }
        if focus == .right, case let .browser(tabs) = right { return tabs }
        return nil
    }

    private func setSharedKeyboardMode(_ mode: TerminalPhoneKeyboardMode) {
        if mode == .closed { focusedBrowser?.dismissKeyboardInput() }
        keyboardMode = mode
    }

    private var focusedTabID: UUID? {
        focusedTerminal?.tabID
    }

    @ViewBuilder
    private func rightPane(_ pane: RightPane) -> some View {
        switch pane {
        case .terminal:
            if let secondary = model.secondaryTerminal {
                terminal(secondary, side: .right)
            } else {
                ProgressView("terminal.tab.creating")
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
        case .browser(let tabs):
            browserPane(tabs: tabs, close: { closeSplit() })
        }
    }

    private func browserPane(tabs: RemoteBrowserTabs? = nil, url: URL? = nil,
                             close: @escaping () -> Void) -> some View {
        let visible = url != nil || presentation == nil
        return RemoteBrowserView(session: browser, tabs: tabs, initialURL: url, inSplitPane: isSplit,
                                 hasInputFocus: visible && focus == .right, usesJIKAKeyboard: keyboardMode == .custom,
                                 onTabsReady: { if url != nil { requestedBrowser = $0 } },
                                 onKeyboardModeChange: { mode in
                                     guard visible, focus == .right, mode != .closed || keyboardMode == .system else { return }
                                     keyboardMode = mode
                                 },
                                 onActivate: { focus = .right }, onBack: close)
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay(alignment: .top) { focusIndicator(for: .right) }
    }

    @ViewBuilder
    private func focusIndicator(for side: Focus) -> some View {
        if isSplit, focus == side {
            Rectangle().fill(JIKAStyle.accent).frame(height: 2)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func terminal(_ attachment: RemoteTerminalAttachment, side: Focus) -> some View {
        let focused = focus == side && (side == .left || presentation == nil)
        return PhoneTerminalPane(model: model, attachment: attachment, paneFocused: focused,
                                 tabOverviewVisible: tabNavigation.showsList,
                                 peerName: peerName, onReturn: onReturn, onOpenURL: linkHandler,
                                 sharedKeyboardMode: keyboardMode, usesSharedKeyboard: isSplit,
                                 onKeyboardModeChange: { mode in
                                     if focus == side { keyboardMode = mode }
                                 })
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(!focused)
            .overlay {
                if !focused {
                    Button {
                        focus = side
                    } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(side == .left ? Text("terminal.split.focus.left") : Text("terminal.split.focus.right"))
                    .accessibilityIdentifier(side == .left ? "terminal.split.focus.left" : "terminal.split.focus.right")
                }
            }
            .overlay(alignment: .top) { focusIndicator(for: side) }
    }

    var menu: some View {
        PhoneTerminalPane(model: model, attachment: primary, paneFocused: true, peerName: peerName,
                          onReturn: onReturn, onOpenURL: onOpenURL).menu
    }

    private var canBrowse: Bool { !model.isGuestTerminal && browser.allowed }
    private var canSplitTerminal: Bool { model.remoteTerminalSplitSupported && primary.tabID != nil }
    private var showsSplitControl: Bool {
        canSplit && presentation == nil && (right != nil || canBrowse ||
            (canSplitTerminal && (model.remoteTerminalTabs.count > 1 || model.canCreateRemoteTerminalTab)))
    }

    private var linkHandler: ((URL) -> Void)? {
        guard canBrowse else { return nil }
        return { url in
            guard canSplit else { onOpenURL?(url); return }
            if let presentation {
                if let requestedBrowser {
                    requestedBrowser.openTerminalLink(url)
                    focus = .right
                    return
                }
                focusBeforePresentation = .right
                closePresentation(presentation)
            }
            openBrowser(url: url)
        }
    }

    private var splitMenu: some View {
        Menu {
            if canSplitTerminal {
                Section("terminal.split.right.terminal") {
                    ForEach(model.remoteTerminalTabs.filter { $0.id != primary.tabID }) { tab in
                        Button { openTerminal(tab.id) } label: {
                            Label(L(.terminalTabNumberTitle(tab.number, tabNavigation.item(tab, in: model).name)),
                                  systemImage: model.secondaryTerminal?.tabID == tab.id ? "checkmark" : "terminal")
                        }
                    }
                    if model.canCreateRemoteTerminalTab {
                        Button("terminal.split.new", systemImage: "plus") {
                            right = .terminal
                            focus = model.secondaryTerminal == nil ? .left : .right
                            model.createSecondaryTerminalTab()
                        }
                    }
                }
            }
            if canBrowse {
                Button("terminal.split.browser", systemImage: "globe") { openBrowser() }
            }
            if right != nil {
                Button("terminal.split.close", systemImage: "rectangle") { closeSplit() }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .foregroundStyle(right == nil ? JIKAStyle.ink : JIKAStyle.accent)
                .frame(width: 44, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("terminal.split.title")
        .accessibilityIdentifier("terminal.split.menu")
    }

    private func openTerminal(_ tabID: UUID) {
        guard tabID != primary.tabID else { return }
        model.openSecondaryTerminal(tabID: tabID)
        if model.secondaryTerminal?.tabID == tabID {
            right = .terminal
            focus = .right
        }
    }

    private func openBrowser(url: URL? = nil) {
        guard canSplit, canBrowse else { return }
        if case let .browser(tabs) = right {
            if let url { tabs.openTerminalLink(url) }
        } else {
            model.closeSecondaryTerminal()
            right = .browser(RemoteBrowserTabs(session: browser, initialURL: url, inSplitPane: true))
        }
        focus = .right
    }

    private func selectTab(_ id: UUID) {
        if id == primary.tabID {
            focus = .left
            return
        }
        if presentation == nil, case .terminal = right, focus == .right || id == model.secondaryTerminal?.tabID {
            openTerminal(id)
        } else {
            focus = .left
            model.selectRemoteTerminalTab(id)
        }
    }

    private func createTab() {
        if presentation == nil, case .terminal = right, focus == .right { model.createSecondaryTerminalTab() }
        else {
            focus = .left
            model.createRemoteTerminalTab()
        }
    }

    private func closeSplit(keepingFocusedTab: Bool = false) {
        guard right != nil else { return }
        let keep = keepingFocusedTab && presentation == nil && focus == .right ? model.secondaryTerminal?.tabID : nil
        right = nil
        if presentation == nil { focus = .left }
        model.closeSecondaryTerminal()
        if let keep { model.selectRemoteTerminalTab(keep) }
    }
}
