import SwiftUI
import WebKit

@MainActor
struct RemoteBrowserView: View {
    @ObservedObject private var session: BrowserTunnelSession
    @StateObject private var tabs: RemoteBrowserTabs
    @StateObject private var bookmarks: BrowserBookmarks
    @StateObject private var search = BrowserPageFind()
    #if os(iOS)
    @Environment(\.viewerCameraEdge) private var cameraEdge
    #endif
    @Environment(\.dismiss) private var dismiss
    @State private var panel: Panel?
    @State private var showsMenu = false
    #if os(macOS)
    private var workspaceSelected: Bool?
    @State private var showsBookmarks = false
    #else
    @State private var dockHeight: CGFloat = 58
    #endif
    private let onBack: (() -> Void)?
    private var backTitle: LocalizedStringKey
    #if os(iOS)
    private var inSplitPane = false
    private var hasInputFocus = true
    private var onActivate: (() -> Void)?
    private var onTabsReady: ((RemoteBrowserTabs) -> Void)?
    private var usesJIKAKeyboard = false
    private var onKeyboardModeChange: (TerminalPhoneKeyboardMode) -> Void = { _ in }
    @State private var systemKeyboardTab: UUID?
    @State private var dismissingKeyboardTab: UUID?
    #endif

    fileprivate enum Panel: Identifiable {
        #if os(iOS)
        case tabs, bookmarks
        #endif
        case settings, ports
        var id: Self { self }
    }

    init(session: BrowserTunnelSession, tabs: RemoteBrowserTabs? = nil, initialURL: URL? = nil, supportsSplitKeyboard: Bool = false,
         onBack: (() -> Void)? = nil) {
        self.session = session
        self.onBack = onBack
        #if os(iOS)
        backTitle = initialURL == nil ? "browser.connection.back" : "browser.terminal.back"
        #else
        backTitle = "action.close"
        #endif
        _tabs = StateObject(wrappedValue: tabs ?? RemoteBrowserTabs(session: session, initialURL: initialURL, inSplitPane: supportsSplitKeyboard))
        _bookmarks = StateObject(wrappedValue: session.makeBookmarks())
    }

    #if os(iOS)
    init(session: BrowserTunnelSession, tabs: RemoteBrowserTabs? = nil, initialURL: URL? = nil, inSplitPane: Bool,
         hasInputFocus: Bool, usesJIKAKeyboard: Bool = false,
         onTabsReady: ((RemoteBrowserTabs) -> Void)? = nil,
         onKeyboardModeChange: @escaping (TerminalPhoneKeyboardMode) -> Void = { _ in },
         onActivate: @escaping () -> Void, onBack: @escaping () -> Void) {
        self.init(session: session, tabs: tabs, initialURL: initialURL, supportsSplitKeyboard: true, onBack: onBack)
        self.inSplitPane = inSplitPane
        self.usesJIKAKeyboard = usesJIKAKeyboard
        self.onKeyboardModeChange = onKeyboardModeChange
        self.hasInputFocus = hasInputFocus
        self.onActivate = onActivate
        self.onTabsReady = onTabsReady
        backTitle = inSplitPane ? "action.close" : "browser.terminal.back"
    }
    private var activateInputPane: (() -> Void)? {
        guard inSplitPane, let onActivate else { return nil }
        // WebKit can report the tapped field before SwiftUI updates hasInputFocus.
        return {
            onActivate()
            tabs.selectedTab.splitKeyboard?.requestKeyboard = { requestBrowserKeyboard() }
        }
    }
    #endif

    private var browserMenu: some View {
        BrowserMenu(tab: tabs.selectedTab, close: { showsMenu = false },
                    bookmarks: showBookmarkPanel, show: showPanel, find: showFind, backTitle: backTitle, back: leave)
    }

    private var pageNotices: some View {
        VStack(spacing: 0) {
            BrowserPageError(tab: tabs.selectedTab)
            BrowserPortNotice(tab: tabs.selectedTab, show: { panel = .ports })
                .id(tabs.selectedTab.id)
            if search.isPresented { BrowserPageFindBar(search: search, tab: tabs.selectedTab) }
        }
    }

    #if os(macOS)
    init(session: BrowserTunnelSession, tabs: RemoteBrowserTabs, workspaceSelected: Bool, onBack: @escaping () -> Void) {
        self.init(session: session, tabs: tabs, onBack: onBack)
        self.workspaceSelected = workspaceSelected
    }

    private var browserContent: some View {
        VStack(spacing: 0) {
            MacBrowserToolbar(tabs: tabs, tab: tabs.selectedTab)
                .id(tabs.selectedTab.id)
            MacBrowserTabBar(tabs: tabs, showsBookmarks: $showsBookmarks) {
                macBrowserIconButton("browser.menu.title", "ellipsis", id: "browser.menu") { showsMenu.toggle() }
                    .popover(isPresented: $showsMenu, arrowEdge: .bottom) { browserMenu }
            }
            HStack(spacing: 0) {
                if showsBookmarks {
                    BrowserBookmarksContent(bookmarks: bookmarks, tab: tabs.selectedTab) { url in
                        tabs.selectedTab.navigate(url)
                    }
                    .frame(width: 190)
                    .background(JIKAStyle.sidebar)
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(JIKAStyle.separatorStrong).frame(width: 1).allowsHitTesting(false)
                    }
                    .accessibilityIdentifier("browser.bookmarks.sidebar")
                }
                VStack(spacing: 0) {
                    pageNotices
                    BrowserCanvas(tab: tabs.selectedTab, bookmarks: bookmarks, macName: session.peerName)
                        .modifier(BrowserSiteDialogPresenter(dialogs: tabs.selectedTab.siteDialogs,
                                                             isAvailable: panel == nil && !showsMenu))
                        .id(tabs.selectedTab.id)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
    #else
    private var browserContent: some View {
        GeometryReader { geometry in
            ZStack {
                BrowserCanvas(tab: tabs.selectedTab, bookmarks: bookmarks, macName: session.peerName,
                              dockHeight: dockHeight, safeArea: geometry.safeAreaInsets,
                              inSplitPane: inSplitPane, onActivate: activateInputPane)
                    .modifier(BrowserSiteDialogPresenter(dialogs: tabs.selectedTab.siteDialogs,
                                                         isAvailable: hasInputFocus && panel == nil && !showsMenu))
                    .id(tabs.selectedTab.id)
                MovableViewerMenuButton(label: "browser.menu.title", identifier: "browser.menu",
                                        avoidsDisplayOcclusions: true, open: {
                                            onActivate?()
                                            showsMenu = true
                                        }) { button in
                    button.popover(isPresented: $showsMenu) { browserMenu }
                }
                .padding(.bottom, dockHeight)
                // The Duo reserves this entire edge, even below the camera and status controls.
                // Let the menu use it; its drag bounds already avoid each actual occlusion.
                .ignoresSafeArea(.container, edges: cameraEdge)
            }
            .overlay(alignment: .bottom) {
                BrowserAddressDock(tabs: tabs, tab: tabs.selectedTab, hasInputFocus: hasInputFocus,
                                   onActivate: activateInputPane, showTabs: { panel = .tabs })
                    .id(tabs.selectedTab.id)
                    .frame(maxWidth: 680)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
            }
        }
        .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
            pageNotices
        }
    }
    #endif

    var body: some View {
        Group {
            #if os(macOS)
            if workspaceSelected != false { keyboardContent }
            #else
            keyboardContent
            #endif
        }
        .sheet(item: $panel) { panel in
            switch panel {
            #if os(iOS)
            case .bookmarks: BrowserBookmarkList(bookmarks: bookmarks, tab: tabs.selectedTab)
            case .tabs: BrowserTabPicker(tabs: tabs)
            #endif
            case .settings: BrowserSettingsView(authorities: tabs.authorities, peerName: session.peerName, clearData: tabs.clearWebsiteData)
            case .ports: BrowserPortSettingsView(tab: tabs.selectedTab)
            }
        }
        .task { await tabs.start() }
        #if os(iOS)
        .onAppear { onTabsReady?(tabs) }
        #endif
        .onChange(of: tabs.selectedTab.id as UUID) { _, _ in search.close() }
        .onChange(of: session.allowed) { _, allowed in
            if !allowed { leave() }
        }
        .onDisappear {
            search.close()
            #if os(macOS)
            // The workspace owns these pages across tab and navigation changes.
            if workspaceSelected == nil { tabs.stop() }
            #else
            tabs.stop()
            #endif
        }
    }

    private var keyboardContent: some View {
        browserContent
        #if os(iOS)
        .environment(\.splitBrowserKeyboard, inSplitPane ? BrowserKeyboardConfiguration(
            usesJIKAKeyboard: usesJIKAKeyboard, requestKeyboard: requestBrowserKeyboard
        ) : nil)
        .browserViewportPlacement(inSplitPane: inSplitPane, onActivate: onActivate)
        .onChange(of: keyboardState, initial: true) { _, state in configureKeyboard(state) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            guard keyboardState.active, !usesJIKAKeyboard, let input = tabs.selectedTab.splitKeyboard,
                  input.field?.isFirstResponder == true || input.webView?.editorResponder != nil else { return }
            dismissingKeyboardTab = nil
            systemKeyboardTab = tabs.selectedTab.id
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification),
                   perform: handleSystemKeyboardDismissal)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification),
                   perform: handleSystemKeyboardDismissal)
        .onChange(of: hasInputFocus) { _, focused in
            if !focused {
                tabs.dismissKeyboardInput()
                search.close()
            }
        }
        .background { browserShortcuts }
        #else
        .onReceive(NotificationCenter.default.publisher(for: .browserFindAction)) { notification in
            guard notification.object as? RemoteBrowserTabs === tabs, panel == nil, !showsMenu,
                  let action = notification.userInfo?["action"] as? String else { return }
            if action == "show" || !search.isPresented { showFind() }
            else { search.find(backwards: action == "previous") }
        }
        #endif
    }

    #if os(iOS)
    private var browserShortcuts: some View {
        Group {
            Button("browser.tab.new") { _ = tabs.addTab() }.keyboardShortcut("t", modifiers: .command)
            Button("browser.find.title") { showFind() }.keyboardShortcut("f", modifiers: .command)
        }
        .disabled(!hasInputFocus || panel != nil || showsMenu)
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func handleSystemKeyboardDismissal(_ notification: Notification) {
        guard systemKeyboardTab == tabs.selectedTab.id, keyboardState.active, !usesJIKAKeyboard,
              let input = tabs.selectedTab.splitKeyboard,
              let window = input.field?.window ?? input.webView?.window else { return }
        if let source = notification.object as? UIScreen, source !== window.windowScene?.screen { return }
        let visible = notification.keyboardEndFrame(in: window).map { !window.bounds.intersection($0).isEmpty } ?? false
        if notification.name == UIResponder.keyboardWillHideNotification {
            dismissingKeyboardTab = visible ? nil : systemKeyboardTab
            return
        }
        defer { dismissingKeyboardTab = nil }
        // Undocking can emit a standalone didHide before reporting the floating frame.
        guard !visible, dismissingKeyboardTab == systemKeyboardTab else { return }
        systemKeyboardTab = nil
        onKeyboardModeChange(.closed)
    }

    private func configureKeyboard(_ state: KeyboardState) {
        guard let keyboard = tabs.selectedTab.splitKeyboard else { return }
        keyboard.usesJIKAKeyboard = state.custom
        if state.active { keyboard.requestKeyboard = { requestBrowserKeyboard() } }
        else { keyboard.requestKeyboard = nil }
        keyboard.webView?.usesJIKAKeyboard = state.custom
        if !state.active || state.custom || state.tab != systemKeyboardTab {
            systemKeyboardTab = nil
            dismissingKeyboardTab = nil
        }
    }

    private struct KeyboardState: Equatable {
        let tab: UUID
        let active: Bool
        let custom: Bool
    }

    private var keyboardState: KeyboardState {
        KeyboardState(tab: tabs.selectedTab.id, active: inSplitPane && hasInputFocus && panel == nil && !showsMenu,
                      custom: usesJIKAKeyboard)
    }

    private func requestBrowserKeyboard() {
        guard inSplitPane, panel == nil, !showsMenu else { return }
        dismissingKeyboardTab = nil
        if !usesJIKAKeyboard { systemKeyboardTab = tabs.selectedTab.id }
        onKeyboardModeChange(usesJIKAKeyboard ? .custom : .system)
    }
    #endif

    private func showBookmarkPanel() {
        showsMenu = false
        #if os(macOS)
        showsBookmarks = true
        #else
        panel = .bookmarks
        #endif
    }

    private func showPanel(_ panel: Panel) {
        showsMenu = false
        self.panel = panel
    }

    private func showFind() {
        showsMenu = false
        guard tabs.selectedTab.url != nil, let view = tabs.selectedTab.webView else { return }
        search.present(in: view)
    }

    private func leave() {
        showsMenu = false
        tabs.stop()
        if let onBack { onBack() } else { dismiss() }
    }
}

@MainActor
private struct BrowserMenu: View {
    @ObservedObject var tab: RemoteBrowserTab
    let close: () -> Void
    let bookmarks: () -> Void
    let show: (RemoteBrowserView.Panel) -> Void
    let find: () -> Void
    let backTitle: LocalizedStringKey
    let back: () -> Void

    var body: some View {
        let pageURL = tab.url.flatMap { BrowserAddress.isWebURL($0) ? $0 : nil }
        let height: CGFloat = 194 + (pageURL == nil ? 0 : 132) + (tab.portSettingsOrigin == nil ? 0 : 44)
        ViewerMenuPanel(layout: .menu(title: "browser.title", height: height), closeID: "browser.menu.close", close: close) {
            ViewerMenuAction("browser.bookmarks.title", icon: "book", id: "browser.bookmarks.show", perform: bookmarks)
            if let pageURL {
                ViewerMenuAction("browser.find.title", icon: "magnifyingglass", id: "browser.find.show", perform: find)
                ViewerMenuAction("browser.url.copy", icon: "doc.on.doc", id: "browser.url.copy") {
                    if CopyButton.copyToClipboard(pageURL.absoluteString) { close() }
                }
                ShareLink(item: pageURL) {
                    Label("browser.url.share", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("browser.url.share")
            }
            if tab.portSettingsOrigin != nil {
                ViewerMenuAction("browser.ports.title", icon: "network", id: "browser.ports.show") { show(.ports) }
            }
            ViewerMenuAction("browser.settings.title", icon: "gearshape", id: "browser.settings.show") { show(.settings) }
            Divider()
            ViewerMenuAction(backTitle, icon: "chevron.backward", id: "browser.back", perform: back)
        }
    }
}

@MainActor
private struct BrowserPortNotice: View {
    @ObservedObject var tab: RemoteBrowserTab
    let show: () -> Void
    @State private var dismissed: Set<UInt16> = []
    @State private var justAllowed: UInt16?
    @State private var failure: String?

    var body: some View {
        notice.onChange(of: tab.portSettingsOrigin) { _, _ in
            dismissed.removeAll()
            justAllowed = nil
            failure = nil
        }
    }

    @ViewBuilder private var notice: some View {
        let pending = tab.suggestedPorts.filter { !dismissed.contains($0) }
        let allowed = justAllowed.flatMap { tab.additionalPorts.contains($0) ? $0 : nil }
        if let origin = tab.portSettingsOrigin, !pending.isEmpty || allowed != nil {
            HStack(spacing: 8) {
                Image(systemName: "network").foregroundStyle(.secondary)
                if let failure {
                    Text(verbatim: failure).font(.subheadline)
                    Spacer(minLength: 0)
                    Button("browser.ports.review") { self.failure = nil; show() }
                } else if pending.count == 1, let port = pending.first {
                    Text(.browserPortsRequested(String(port))).font(.subheadline)
                    Spacer(minLength: 0)
                    Button("browser.ports.allow") {
                        Task {
                            do {
                                try await tab.setPort(port, allowed: true, on: origin)
                                if tab.portSettingsOrigin == origin { justAllowed = port }
                            } catch is CancellationError {
                            } catch { if tab.portSettingsOrigin == origin { failure = error.localizedDescription } }
                        }
                    }
                    .disabled(tab.updatingPorts)
                    .accessibilityIdentifier("browser.ports.allow")
                } else if !pending.isEmpty {
                    Text("browser.ports.notice").font(.subheadline)
                    Spacer(minLength: 0)
                    Button("browser.ports.review", action: show).accessibilityIdentifier("browser.ports.review")
                } else if let allowed {
                    Text(.browserPortsGranted(String(allowed))).font(.subheadline)
                    Spacer(minLength: 0)
                    Button("browser.reload") { self.justAllowed = nil; tab.reload() }
                        .accessibilityIdentifier("browser.ports.reload")
                }
                Button {
                    dismissed.formUnion(pending)
                    justAllowed = nil
                    failure = nil
                } label: {
                    Label("action.close", systemImage: "xmark").labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 12)
            .background(.regularMaterial)
            .onDisappear { failure = nil }
        }
    }
}

#if os(iOS)
private extension RemoteBrowserTab {
    var pageColorScheme: ColorScheme? {
        guard url != nil, let color = webView?.underPageBackgroundColor else { return nil }
        return BrowserPageBackdrop.isDark(color) ? .dark : .light
    }
}

private extension View {
    @ViewBuilder
    func browserStatusBar(_ scheme: ColorScheme?) -> some View {
        if #available(iOS 27, *) {
            toolbarColorScheme(scheme, for: .statusBar)
        } else {
            self
        }
    }

    @ViewBuilder
    func browserViewportPlacement(inSplitPane: Bool, onActivate: (() -> Void)?) -> some View {
        if inSplitPane {
            clipped().simultaneousGesture(TapGesture().onEnded { onActivate?() })
        } else if #available(iOS 27.1, *) {
            modifier(DuoBrowserViewportPlacement())
        } else {
            self
        }
    }

    @ViewBuilder
    func browserGlass() -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: .capsule)
        } else {
            background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.13)).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
    }
}

@available(iOS 27.1, *)
private struct DuoBrowserViewportPlacement: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var verticalBarEdge
    @State private var hasHinge = false
    @State private var isPortrait = false

    func body(content: Content) -> some View {
        let useTopRow = hasHinge && isPortrait
        content
            .ignoresSafeArea(.container, edges: useTopRow ? .top : [])
            // A horizontal status bar occupies this row; a side bar leaves it free.
            .toolbarVisibility(useTopRow && verticalBarEdge == nil ? .hidden : .automatic, for: .statusBar)
            .onHingeChange { _, state in hasHinge = state.hinge != nil }
            .background {
                // The keyboard can make a portrait browser's content wider than it is tall.
                Color.clear
                    .onGeometryChange(for: Bool.self) { $0.size.height > $0.size.width } action: { isPortrait = $0 }
                    .ignoresSafeArea()
            }
    }
}
#endif

@MainActor
private struct BrowserCanvas: View {
    @ObservedObject var tab: RemoteBrowserTab
    let bookmarks: BrowserBookmarks
    let macName: String?
    #if os(iOS)
    let dockHeight: CGFloat
    let safeArea: EdgeInsets
    let inSplitPane: Bool
    let onActivate: (() -> Void)?
    #endif

    var body: some View {
        ZStack {
            #if os(macOS)
            JIKAStyle.browserStartBackground
            #else
            JIKAStyle.browserStartBackground.ignoresSafeArea(.container, edges: inSplitPane ? [] : .all)
            #endif
            if let webView = tab.webView {
                #if os(macOS)
                BrowserPageView(webView: webView)
                    .opacity(tab.url == nil ? 0 : 1)
                    .allowsHitTesting(tab.url != nil)
                    .accessibilityHidden(tab.url == nil)
                #else
                BrowserPageView(webView: webView, topInset: inSplitPane ? 0 : safeArea.top,
                                bottomInset: dockHeight + (inSplitPane ? 0 : safeArea.bottom),
                                onActivate: onActivate)
                    .ignoresSafeArea(.container, edges: inSplitPane ? [] : .all)
                    .browserStatusBar(inSplitPane ? nil : tab.pageColorScheme)
                    .opacity(tab.url == nil ? 0 : 1)
                    .allowsHitTesting(tab.url != nil)
                    .accessibilityHidden(tab.url == nil)
                #endif
            }
            if tab.url == nil {
                BrowserStartPage(bookmarks: bookmarks, macName: macName, open: { tab.navigate($0) })
                    #if os(iOS)
                    .padding(.bottom, dockHeight)
                    #endif
            }
        }
    }
}

@MainActor
private struct BrowserStartPage: View {
    @ObservedObject var bookmarks: BrowserBookmarks
    let macName: String?
    let open: (URL) -> Void
    private static let examples = ["localhost:3000", "192.168.1.10:8080", "example.com"]

    private var route: some View {
        Group {
            if let macName { Text(.browserStartVia(macName)) } else { Text("browser.start.via.unnamed") }
        }
        .font(.title3.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
    }

    private var hint: some View {
        Text("browser.start.hint").font(.callout).foregroundStyle(.secondary)
    }

    private var introduction: some View {
        VStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            route
            hint
            VStack(alignment: .leading, spacing: 6) {
                Text("browser.start.examples").font(.caption).foregroundStyle(.secondary)
                ForEach(Self.examples, id: \.self) { example in
                    Text(verbatim: example).font(.callout.monospaced())
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
            .accessibilityElement(children: .combine)
            Text("browser.bookmarks.empty").font(.footnote).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        if bookmarks.items.isEmpty {
            // A short split pane keeps the sentence that says where pages are opened from.
            ViewThatFits(in: .vertical) {
                introduction
                VStack(spacing: 8) { route; hint }
                // Accessibility text sizes outgrow even the short form.
                ScrollView { VStack(spacing: 8) { route; hint } }
                    .scrollIndicators(.hidden)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            #if os(iOS)
            // The movable menu button rests against either side edge.
            .padding(.horizontal, 56)
            #else
            .padding(.horizontal, 24)
            #endif
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("browser.start.empty")
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("browser.bookmarks.title")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 166), spacing: 10)], spacing: 10) {
                        ForEach(bookmarks.items) { bookmark in
                            Button {
                                open(bookmark.url)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(JIKAStyle.accentText)
                                        .frame(width: 32, height: 36)
                                        .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: bookmark.title)
                                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                                        Text(verbatim: bookmark.url.absoluteString)
                                            .font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(12)
                                .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: 14))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("browser.start.bookmarks")
        }
    }
}

@MainActor
private struct BrowserPageError: View {
    @ObservedObject var tab: RemoteBrowserTab

    var body: some View {
        if let error = tab.pageError {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: error.message)
                if let certificate = error.certificate {
                    BrowserCertificateButton(certificate: certificate)
                        .id(error.id)
                }
            }
            .font(.callout)
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: 470, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
    }
}

private struct BrowserCertificateButton: View {
    let certificate: BrowserCertificate
    @State private var isPresented = false

    var body: some View {
        Button("browser.certificate.show") { isPresented = true }
            .accessibilityIdentifier("browser.certificate.show")
            .sheet(isPresented: $isPresented) {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if let host = certificate.host { field("browser.certificate.site", host) }
                            if let subject = certificate.subject { field("browser.certificate.subject", subject) }
                            field("browser.certificate.issuer", certificate.issuer ?? L("status.unavailable"))
                            field("browser.certificate.fingerprint", certificate.fingerprint)
                                .monospaced()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    }
                    .navigationTitle("browser.certificate.title")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("action.done") { isPresented = false }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 380, idealWidth: 450, minHeight: 310)
                #else
                .presentationDetents([.medium, .large])
                #endif
            }
    }

    private func field(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.body).textSelection(.enabled)
        }
    }
}

extension BrowserAddress.Display.Connection {
    // Only an accepted certificate earns the lock. Plain HTTP gets a warning, never a lock.
    var symbol: String {
        switch self {
        case .secure: return "lock.fill"
        case .unconfirmed: return "globe"
        case .notSecure: return "exclamationmark.triangle.fill"
        case .local: return "desktopcomputer"
        }
    }

    var label: LocalizedStringResource? {
        switch self {
        case .secure: return "browser.address.secure"
        case .unconfirmed: return nil
        case .notSecure: return "browser.address.not.secure"
        case .local: return "browser.address.local"
        }
    }
}

/// The address while it is not being edited. Editing shows the whole URL.
@MainActor
struct BrowserAddressLabel: View {
    let url: URL
    let display: BrowserAddress.Display?

    var body: some View {
        if let display {
            HStack(spacing: 5) {
                icon(display.connection)
                // A long name loses its beginning, never the end that identifies the site. An IPv6 address
                // keeps both its network prefix and its end.
                Text(verbatim: display.host).truncationMode(display.host.hasPrefix("[") ? .middle : .head)
            }
        } else {
            Text(verbatim: url.absoluteString).truncationMode(.middle)
        }
    }

    @ViewBuilder
    private func icon(_ connection: BrowserAddress.Display.Connection) -> some View {
        let image = Image(systemName: connection.symbol)
            .imageScale(.small)
            .foregroundStyle(connection == .notSecure ? JIKAStyle.warning : Color.secondary)
        if let label = connection.label {
            image.accessibilityLabel(Text(label))
        } else {
            image.accessibilityHidden(true)
        }
    }
}

#if os(iOS)
@MainActor
private func browserDockIconButton(_ label: LocalizedStringKey, _ symbol: String,
                        action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label(label, systemImage: symbol)
            .labelStyle(.iconOnly)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(width: 44, height: 46)
            .contentShape(Rectangle())
    }
}

@MainActor
struct BrowserAddressEditingRow<Address: View>: View {
    let showsClear: Bool
    let onClear: () -> Void
    let onCancel: () -> Void
    @ViewBuilder let addressField: () -> Address

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                addressField().padding(.leading, 16)
                if showsClear {
                    browserDockIconButton("browser.address.clear", "xmark.circle.fill", action: onClear)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("browser.address.clear")
                }
            }
            .frame(minHeight: 46)
            .browserGlass()
            Button(action: onCancel) {
                Text("action.cancel")
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 46)
                    .contentShape(Capsule())
            }
            .browserGlass()
            .layoutPriority(1)
            .accessibilityIdentifier("browser.address.cancel")
        }
        .buttonStyle(.plain)
    }
}

@MainActor
private struct BrowserAddressDock: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var tabs: RemoteBrowserTabs
    @ObservedObject var tab: RemoteBrowserTab
    let hasInputFocus: Bool
    let onActivate: (() -> Void)?
    let showTabs: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.splitBrowserKeyboard) private var splitKeyboard
    @FocusState private var focused: Bool
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 6) {
            if editing {
                BrowserAddressEditingRow(showsClear: !draft.isEmpty, onClear: {
                    draft = ""
                    focused = true
                }, onCancel: endEditing) { addressField }
            } else if typeSize.isAccessibilitySize {
                VStack(spacing: 6) {
                    addressControl
                    HStack(spacing: 6) {
                        navigationControls
                        Spacer(minLength: 0)
                        tabsButton
                    }
                }
            } else {
                navigationControls
                addressControl
                tabsButton
            }
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, tab.pageColorScheme ?? colorScheme)
        .onChange(of: focused) { wasFocused, isFocused in
            if wasFocused && !isFocused { editing = false }
        }
        .onChange(of: hasInputFocus) { _, active in
            if !active { endEditing() }
        }
        .onChange(of: tab.addressFocusRequest) { _, _ in
            if hasInputFocus { beginAddressEditing() }
        }
    }

    @ViewBuilder
    private var addressField: some View {
        if let splitKeyboard, let keyboard = tab.splitKeyboard {
            BrowserKeyboardTextField(text: $draft, keyboard: keyboard, usesJIKAKeyboard: splitKeyboard.usesJIKAKeyboard,
                                     title: "browser.url.placeholder", identifier: "browser.address",
                                     returnKey: .go, focusRequest: 0, requestKeyboard: splitKeyboard.requestKeyboard,
                                     submit: submit, endEditing: { editing = false })
        } else { systemAddressField }
    }

    private var systemAddressField: some View {
        TextField("browser.url.placeholder", text: $draft)
            .textFieldStyle(.plain)
            .focused($focused)
            .keyboardType(.webSearch)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit(submit)
            .onAppear { focused = true }
            .accessibilityIdentifier("browser.address")
    }

    private var navigationControls: some View {
        HStack(spacing: 0) {
            browserDockIconButton("browser.page.back", "chevron.backward") { tab.traverse(forward: false) }
                .disabled(!tab.canGoBack)
                .accessibilityIdentifier("browser.page.back")
            browserDockIconButton("browser.forward", "chevron.forward") { tab.traverse(forward: true) }
                .disabled(!tab.canGoForward)
                .accessibilityIdentifier("browser.forward")
        }
        .browserGlass()
    }

    private var addressControl: some View {
        HStack(spacing: 0) {
            Button(action: beginAddressEditing) {
                Group {
                    if let url = tab.addressURL {
                        BrowserAddressLabel(url: url, display: tab.addressDisplay)
                    } else {
                        Label("browser.url.placeholder", systemImage: "magnifyingglass")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .lineLimit(typeSize.isAccessibilitySize && tab.addressURL == nil ? 2 : 1)
                .frame(maxWidth: .infinity, minHeight: 46)
                .padding(.horizontal, 5)
                .contentShape(Rectangle())
            }
            .accessibilityValue(Text(verbatim: tab.addressURL?.absoluteString ?? ""))
            .accessibilityIdentifier("browser.address.display")
            if tab.loading {
                browserDockIconButton("browser.stop.loading", "xmark") { tab.stopLoading() }
                    .accessibilityIdentifier("browser.stop.loading")
            } else if tab.addressURL != nil {
                browserDockIconButton("browser.reload", "arrow.clockwise") { tab.reload() }
                    .accessibilityIdentifier("browser.reload")
            }
        }
        .overlay(alignment: .bottom) {
            if tab.loading {
                ProgressView(value: tab.progress).progressViewStyle(.linear)
                    .tint(JIKAStyle.accentText).padding(.horizontal, 18)
                    .allowsHitTesting(false)
            }
        }
        .browserGlass()
        .browserAddressSwipe(selectNeighbor)
    }

    private var tabsButton: some View {
        Button(action: showTabs) {
            Text(verbatim: String(tabs.tabs.count))
                .font(.caption.bold().monospacedDigit())
                .padding(.horizontal, 4)
                .frame(minWidth: 22, minHeight: 22)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(lineWidth: 1.6) }
                .frame(minWidth: 44, minHeight: 46)
                .contentShape(Capsule())
        }
        .browserGlass()
        .accessibilityLabel("browser.tabs.title")
        .accessibilityValue(Text(verbatim: String(tabs.tabs.count)))
        .accessibilityIdentifier("browser.tabs.show")
    }

    private func selectNeighbor(_ offset: Int) {
        guard !editing, let index = tabs.tabs.firstIndex(where: { $0 === tab }) else { return }
        let next = index + offset
        if tabs.tabs.indices.contains(next) {
            onActivate?()
            tabs.select(tabs.tabs[next])
        }
    }

    private func endEditing() {
        focused = false
        editing = false
    }

    private func beginAddressEditing() {
        onActivate?()
        if tab.pageError?.keepsTypedAddress != true || draft.isEmpty { draft = tab.addressURL?.absoluteString ?? "" }
        editing = true
    }

    private func submit() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        tab.navigate(draft)
        endEditing()
    }
}

@MainActor
private struct BrowserTabPicker: View {
    @ObservedObject var tabs: RemoteBrowserTabs
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(tabs.tabs) { tab in
                BrowserTabRow(tab: tab, selected: tab === tabs.selectedTab, select: {
                    tabs.select(tab)
                    dismiss()
                }, pin: { tabs.togglePinned(tab) }, close: { tabs.close(tab) })
            }
            .listStyle(.plain)
            .navigationTitle("browser.tabs.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        tabs.addTab()
                        dismiss()
                    } label: {
                        Label("browser.tab.new", systemImage: "plus")
                    }
                    .accessibilityIdentifier("browser.tab.add")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

@MainActor
private struct BrowserTabRow: View {
    @ObservedObject var tab: RemoteBrowserTab
    let selected: Bool
    let select: () -> Void
    let pin: () -> Void
    let close: () -> Void

    var body: some View {
        HStack {
            Button(action: select) {
                HStack {
                    Image(systemName: selected ? "checkmark.circle.fill" : "globe")
                        .foregroundStyle(selected ? JIKAStyle.accentText : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: tab.title ?? tab.url?.host() ?? L("browser.tab.new"))
                            .font(.body.weight(.medium)).lineLimit(1)
                        if let url = tab.url {
                            Text(verbatim: url.absoluteString).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button(action: pin) {
                Label(tab.isPinned ? "browser.tab.unpin" : "browser.tab.pin",
                      systemImage: tab.isPinned ? "pin.fill" : "pin")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(tab.isPinned ? JIKAStyle.accentText : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(tab.url == nil)
            .accessibilityIdentifier("browser.tab.pin")
            Button(action: close) {
                Label("browser.tab.close", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("browser.tab.close")
        }
        .buttonStyle(.plain)
    }
}
#endif

#if os(iOS)
@MainActor
private struct BrowserBookmarkList: View {
    @ObservedObject var bookmarks: BrowserBookmarks
    @ObservedObject var tab: RemoteBrowserTab
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            BrowserBookmarksContent(bookmarks: bookmarks, tab: tab) { url in
                tab.navigate(url)
                dismiss()
            }
            .navigationTitle("browser.bookmarks.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif

@MainActor
private struct BrowserBookmarksContent: View {
    @ObservedObject var bookmarks: BrowserBookmarks
    @ObservedObject var tab: RemoteBrowserTab
    let open: (URL) -> Void

    private var currentBookmark: BrowserBookmark? {
        bookmarks.items.first { $0.url == tab.url }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(macOS)
            HStack {
                Text("browser.bookmarks.title")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                addBookmark
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(currentBookmark == nil ? Text("browser.bookmarks.add") : Text("browser.bookmarks.saved"))
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            #else
            addBookmark.padding(12)
            #endif
            Divider()
            if bookmarks.items.isEmpty {
                #if os(macOS)
                Text("browser.bookmarks.empty")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                #else
                ContentUnavailableView("browser.bookmarks.empty", systemImage: "book")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif
            } else {
                List(bookmarks.items) { item in
                    HStack(spacing: 12) {
                        Button {
                            open(item.url)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.title).font(.body.weight(.medium)).lineLimit(1)
                                Text(verbatim: item.url.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        Button(role: .destructive) { bookmarks.remove(item) } label: {
                            Label("browser.bookmarks.remove", systemImage: "trash")
                                .labelStyle(.iconOnly)
                                .padding(6)
                                .contentShape(Rectangle())
                        }
                        .accessibilityValue(Text(verbatim: item.title))
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                #if os(macOS)
                .scrollContentBackground(.hidden)
                #endif
            }
        }
    }

    private var addBookmark: some View {
        Button {
            if let url = tab.url { bookmarks.add(url: url, title: tab.title) }
        } label: {
            if currentBookmark == nil {
                Label("browser.bookmarks.add", systemImage: "bookmark")
            } else {
                Label("browser.bookmarks.saved", systemImage: "bookmark.fill")
            }
        }
        .disabled(tab.url == nil || currentBookmark != nil)
        .accessibilityIdentifier("browser.bookmarks.add")
    }
}

#if os(macOS)
private struct BrowserPageView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct BrowserPageView: UIViewRepresentable {
    let webView: WKWebView
    let topInset: CGFloat
    let bottomInset: CGFloat
    let onActivate: (() -> Void)?

    // Observe the initial touch without competing with WebKit's taps, text selection or scrolling.
    final class PaneTouchObserver: UIGestureRecognizer {
        var onActivate: (() -> Void)?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onActivate?()
            state = .failed
        }
    }

    func makeCoordinator() -> PaneTouchObserver { PaneTouchObserver(target: nil, action: nil) }

    func makeUIView(context: Context) -> WKWebView {
        if onActivate != nil { webView.addGestureRecognizer(context.coordinator) }
        return webView
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onActivate = onActivate
        let insets = UIEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 0)
        if #available(iOS 26, *) {
            if view.obscuredContentInsets != insets { view.obscuredContentInsets = insets }
        } else {
            view.scrollView.contentInsetAdjustmentBehavior = .never
            if view.scrollView.contentInset != insets { view.scrollView.contentInset = insets }
        }
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: PaneTouchObserver) {
        view.removeGestureRecognizer(coordinator)
        coordinator.onActivate = nil
    }
}
#endif
