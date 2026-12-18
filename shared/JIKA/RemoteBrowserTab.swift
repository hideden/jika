import Combine
import Foundation
import Network
import WebKit
#if os(macOS)
import SwiftUI
#endif

@MainActor
final class RemoteBrowserTabs: ObservableObject {
    @Published private(set) var tabs: [RemoteBrowserTab]
    @Published private(set) var selectedTab: RemoteBrowserTab

    private let session: BrowserTunnelSession
    private let gateway: BrowserLocalGateway
    private let tabStore: BrowserTabStore?
    private let browserID = UUID()
    private let inSplitPane: Bool
    private var trustObserver: AnyCancellable?
    private var permissionObserver: AnyCancellable?
    private var stopped = false

    init(session: BrowserTunnelSession, initialURL: URL? = nil, inSplitPane: Bool = false) {
        self.inSplitPane = inSplitPane
        self.session = session
        let gateway = BrowserLocalGateway.shared(for: session)
        self.gateway = gateway
        tabStore = session.tabStore
        if let saved = tabStore?.read()?.pinnedOnly {
            let restored = saved.pages.map { RemoteBrowserTab(session: session, gateway: gateway, inSplitPane: inSplitPane, page: $0) }
            tabs = restored
            selectedTab = restored[saved.selectedIndex]
        } else {
            let first = RemoteBrowserTab(session: session, gateway: gateway, inSplitPane: inSplitPane)
            tabs = [first]
            selectedTab = first
        }
        for tab in tabs { configure(tab) }
        trustObserver = gateway.trustChanged.sink { [weak self] in self?.reopenTabs() }
        permissionObserver = session.$allowed.dropFirst().sink { [weak self] allowed in
            if !allowed { self?.stop() }
        }
        gateway.attach(browserID) { [weak self] error in self?.stop(error: error) }
        if let initialURL { openTerminalLink(initialURL) }
    }

    #if os(iOS)
    func sendKeyboardInput(_ frame: GuestInputFrame) { selectedTab.splitKeyboard?.send(frame) }
    func dismissKeyboardInput() { selectedTab.splitKeyboard?.dismiss() }

    private func accessoryTarget(_ tabID: UUID) -> BrowserKeyboardInput? {
        guard !stopped, session.allowed, selectedTab.id == tabID,
              let target = selectedTab.splitKeyboard, target.requestKeyboard != nil else { return nil }
        return target
    }

    @discardableResult
    func sendAccessoryInput(_ frame: GuestInputFrame, to tabID: UUID) -> Bool {
        accessoryTarget(tabID)?.sendAccessoryInput(frame) ?? false
    }

    func performAccessoryKey(_ key: String, in tabID: UUID) {
        accessoryTarget(tabID)?.performAccessoryKey(key)
    }

    func focusAccessoryEditor(in tabID: UUID) {
        guard let target = accessoryTarget(tabID), !target.hasEditor else { return }
        selectedTab.addressFocusRequest += 1
    }
    #endif

    func openTerminalLink(_ url: URL) {
        guard !stopped, session.allowed, BrowserAddress.isWebURL(url) else { return }
        let tab = selectedTab.isBlank ? selectedTab : addTab()
        tab.navigate(url)
    }

    var authorities: BrowserAuthorities? { gateway.authorities }

    func clearWebsiteData(_ data: BrowserWebsiteData) async {
        await gateway.clearWebsiteData(data)
    }

    func start() async { await selectedTab.start() }

    func select(_ tab: RemoteBrowserTab) {
        guard !stopped, tab !== selectedTab, tabs.contains(where: { $0 === tab }) else { return }
        #if os(iOS)
        selectedTab.splitKeyboard?.requestKeyboard = nil
        selectedTab.splitKeyboard?.dismiss()
        #endif
        selectedTab.siteDialogs.setAvailable(false)
        selectedTab = tab
        saveTabs()
        Task { await tab.start() }
    }

    @discardableResult
    func addTab() -> RemoteBrowserTab {
        guard !stopped else { return selectedTab }
        let tab = RemoteBrowserTab(session: session, gateway: gateway, inSplitPane: inSplitPane)
        configure(tab)
        tabs.append(tab)
        select(tab)
        return tab
    }

    func togglePinned(_ tab: RemoteBrowserTab) {
        guard !stopped, tab.url != nil, tabs.contains(where: { $0 === tab }) else { return }
        tab.isPinned.toggle()
        saveTabs()
    }

    #if os(macOS)
    func moveTab(_ id: UUID, toOffset offset: Int) {
        guard !stopped, (0...tabs.count).contains(offset), let source = tabs.firstIndex(where: { $0.id == id }),
              offset != source, offset != source + 1 else { return }
        tabs.move(fromOffsets: IndexSet(integer: source), toOffset: offset)
        saveTabs()
    }
    #endif

    func close(_ tab: RemoteBrowserTab) {
        guard !stopped, let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        tab.stop()
        if tabs.isEmpty {
            addTab()
        } else if selectedTab === tab {
            select(tabs[min(index, tabs.count - 1)])
        } else {
            saveTabs()
        }
    }

    private func reopenTabs() {
        guard !stopped, let index = tabs.firstIndex(where: { $0 === selectedTab }) else { return }
        let replacements = tabs.map { tab in
            let page = BrowserTabSession.Page(url: tab.addressURL, title: tab.title, pinned: tab.isPinned)
            tab.stop()
            let replacement = RemoteBrowserTab(session: session, gateway: gateway, inSplitPane: inSplitPane, page: page)
            configure(replacement)
            return replacement
        }
        tabs = replacements
        selectedTab = replacements[index]
        Task { await selectedTab.start() }
    }

    private func configure(_ tab: RemoteBrowserTab) {
        tab.pageDidChange = { [weak self] in self?.saveTabs() }
        tab.openLinkInNewTab = { [weak self] request in
            guard let self, !stopped else { return }
            addTab().load(request)
        }
    }

    private func saveTabs() {
        guard !stopped, let tabStore, let index = tabs.firstIndex(where: { $0 === selectedTab }) else { return }
        let pages = tabs.map { BrowserTabSession.Page(url: $0.url, title: $0.title, pinned: $0.isPinned) }
        if let saved = BrowserTabSession(pages: pages, selectedIndex: index).pinnedOnly {
            tabStore.save(saved)
        } else {
            tabStore.forget()
        }
    }

    func stop(error: Error? = nil) {
        guard !stopped else { return }
        stopped = true
        trustObserver = nil
        permissionObserver = nil
        for tab in tabs { tab.stop(error: error) }
        gateway.detach(browserID)
    }
}

/// Each tab owns its WebView, content rules and navigation history. WebKit's data
/// store belongs to the peer registration and its proxy to the active connection.
@MainActor
final class RemoteBrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate {
    let id = UUID()
    let siteDialogs = BrowserSiteDialogs()
    #if os(iOS)
    let splitKeyboard: BrowserKeyboardInput?
    @Published fileprivate(set) var addressFocusRequest = 0
    #endif
    @Published fileprivate(set) var isPinned = false
    @Published private(set) var webView: WKWebView?
    @Published private(set) var url: URL?
    @Published private(set) var retryURL: URL?
    @Published private(set) var title: String?
    @Published private(set) var detectedPorts: [UInt16] = []
    private lazy var portDiscovery = BrowserPortDiscovery { [weak self] ports in
        if self?.detectedPorts != ports { self?.detectedPorts = ports }
    }
    @Published private(set) var loading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    struct PageError: Identifiable {
        let id = UUID()
        let message: String
        var certificate: BrowserCertificate? = nil
        // False for a notice about something the page did, which says nothing about a typed address.
        var keepsTypedAddress = true
    }

    @Published private(set) var pageError: PageError?
    var errorText: String? { pageError?.message }
    private var currentNavigation: WKNavigation?
    // A navigation has started and its page has not committed.
    private var uncommitted = false
    // The main frame's response was accepted. WebKit can still refuse to show it.
    private var responseAccepted = false

    private let session: BrowserTunnelSession
    private let gateway: BrowserLocalGateway
    fileprivate var openLinkInNewTab: ((URLRequest) -> Void)?
    fileprivate var pageDidChange: (() -> Void)?
    private var startup: Task<Void, Never>?
    private var pendingRequest: URLRequest?
    private var requestedGETURL: URL?
    private let ruleID = "JIKA-browser-" + UUID().uuidString
    private var defaultRules: WKContentRuleList?
    private var localRules: WKContentRuleList?
    private var selected: BrowserLoopbackOrigin?
    private var pagePortHolder: UUID?
    @Published private(set) var additionalPorts: [UInt16] = []
    @Published private(set) var updatingPorts = false
    private var portHolders: [UInt16: UUID] = [:]
    private let portRequests = BrowserPortRequests()

    var portSettingsOrigin: BrowserLoopbackOrigin? {
        guard let selected, let current = webView?.url, (try? origin(for: current)) == selected else { return nil }
        return selected
    }

    var suggestedPorts: [UInt16] { detectedPorts.filter { !additionalPorts.contains($0) } }

    // WebKit's own URL names a navigation before it commits. Ahead of the page it
    // belongs to, show only an address the user requested.
    var addressURL: URL? {
        if loading { return requestedGETURL ?? url ?? webView?.url.map(displayURL) }
        return retryURL ?? url
    }

    // WebKit keeps the certificate chain it accepted for the committed page. A requested,
    // restored or failed address is not that page, and neither is one with insecure content.
    var addressCertificateAccepted: Bool {
        guard let view = webView, let shown = addressURL, shown == url,
              view.isLoading || view.url.map(displayURL) == shown else { return false }
        return view.serverTrust != nil && view.hasOnlySecureContent
    }

    var addressDisplay: BrowserAddress.Display? {
        addressURL.flatMap { BrowserAddress.display(for: $0, certificateAccepted: addressCertificateAccepted) }
    }

    private var navigationTask: Task<Void, Never>?
    fileprivate var isBlank: Bool { url == nil && retryURL == nil && pendingRequest == nil && !loading }
    private var generation = 0
    private var stopped = false
    private var userAgentObserver: AnyCancellable?
    private var observations: [NSKeyValueObservation] = []

    fileprivate init(session: BrowserTunnelSession, gateway: BrowserLocalGateway, inSplitPane: Bool, page: BrowserTabSession.Page? = nil) {
        #if os(iOS)
        splitKeyboard = inSplitPane ? BrowserKeyboardInput() : nil
        #endif
        self.session = session
        self.gateway = gateway
        super.init()
        if let destination = page?.url, BrowserAddress.isWebURL(destination) {
            url = destination
            title = page?.title
            isPinned = page?.pinned == true
            // A restored tab performs a fresh navigation when first selected.
            pendingRequest = URLRequest(url: destination)
        }
    }

    func start() async {
        guard session.allowed, !stopped, webView == nil else { return }
        if let startup { return await startup.value }
        if pendingRequest != nil { loading = true }
        let task = Task { [self] in
            do {
                try await gateway.startProxy()
                try checkActive()
                let rules = try await compileRules(origin: nil)
                try checkActive()
                let configuration = Self.configuration(store: gateway.store, rules: rules)
                portDiscovery.install(in: configuration.userContentController)
                defaultRules = rules
                #if os(iOS)
                BrowserPageBackdrop.install(in: configuration.userContentController)
                let view: WKWebView
                if let splitKeyboard {
                    splitKeyboard.install(in: configuration.userContentController)
                    let page = BrowserKeyboardWebView(frame: .zero, configuration: configuration)
                    page.usesJIKAKeyboard = splitKeyboard.usesJIKAKeyboard
                    splitKeyboard.webView = page
                    view = page
                } else {
                    view = WKWebView(frame: .zero, configuration: configuration)
                }
                #else
                let view = WKWebView(frame: .zero, configuration: configuration)
                #endif
                userAgentObserver = BrowserPreferences.shared.bindUserAgent(to: view)
                portRequests.attach(to: view) { [weak self] ticketID, source, destination, method, path in
                    guard let self, let page = portSettingsOrigin, page == source, destination.host == page.host, destination.secure == page.secure,
                          additionalPorts.contains(destination.port), let holder = portHolders[destination.port] else { return }
                    gateway.register(BrowserPortTicket(id: ticketID, holder: holder, source: page.webOrigin,
                                                       path: path, method: method), for: destination)
                }
                view.navigationDelegate = self
                view.uiDelegate = siteDialogs
                webView = view
                observe(view)
                if let request = pendingRequest {
                    pendingRequest = nil
                    load(request)
                }
            } catch {
                if !stopped {
                    startup = nil
                    loading = false
                    pageError = PageError(message: error.localizedDescription)
                }
            }
        }
        startup = task
        await task.value
    }

    static func configuration(store: WKWebsiteDataStore, rules: WKContentRuleList) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        // Public WebKit setting. In this tab it disables WebRTC and WebTransport,
        // whose traffic could otherwise use the viewer's own network.
        configuration.defaultWebpagePreferences.isLockdownModeEnabled = true
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(rules)
        return configuration
    }

    fileprivate func stop(error: Error? = nil) {
        #if os(iOS)
        splitKeyboard?.requestKeyboard = nil
        splitKeyboard?.dismiss()
        #endif
        guard !stopped else { return }
        stopped = true
        siteDialogs.setAvailable(false)
        portDiscovery.reset()
        pageError = error.map { PageError(message: $0.localizedDescription) }
        openLinkInNewTab = nil
        startup?.cancel()
        startup = nil
        pendingRequest = nil
        requestedGETURL = nil
        retryURL = nil
        loading = false
        generation += 1
        navigationTask?.cancel()
        navigationTask = nil
        restoreDefaultRules()
        userAgentObserver = nil
        observations.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
        for suffix in ["-default", "-local", "-local-extra"] {
            WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID + suffix) { _ in }
        }
    }

    func navigate(_ input: String) {
        navigate(BrowserAddress.destination(for: input))
    }

    func navigate(_ destination: URL?) {
        guard let destination, BrowserAddress.isWebURL(destination) else {
            pageError = PageError(message: L("browser.url.invalid"))
            return
        }
        load(URLRequest(url: destination))
    }

    fileprivate func load(_ request: URLRequest) {
        guard !stopped, let destination = request.url else { return }
        requestedGETURL = request.httpMethod == "GET" ? destination : nil
        retryURL = nil
        guard webView != nil else {
            pendingRequest = request
            progress = 0
            loading = true
            // Nothing else retries a start that failed.
            if startup == nil { Task { await start() } }
            return
        }
        prepare(destination) { $0.load(request) }
    }

    func traverse(forward: Bool) {
        guard let view = webView,
              let item = forward ? view.backForwardList.forwardItem : view.backForwardList.backItem else { return }
        requestedGETURL = nil
        prepare(Self.restoringLocalPort(in: item.url)) { $0.go(to: item) }
    }

    func reload() {
        guard let current = webView?.backForwardList.currentItem else {
            if let destination = retryURL ?? url { load(URLRequest(url: destination)) }
            return
        }
        requestedGETURL = nil
        prepare(Self.restoringLocalPort(in: current.url)) { $0.reload() }
    }

    func stopLoading() {
        guard !stopped, loading || webView?.isLoading == true else { return }
        // A first navigation can be stopped before WebKit has a history item.
        if webView?.backForwardList.currentItem == nil { retryURL = requestedGETURL }
        pendingRequest = nil
        requestedGETURL = nil
        navigationTask?.cancel()
        webView?.stopLoading()
        loading = false
    }

    private func prepare(_ destination: URL, action: @escaping (WKWebView) -> WKNavigation?) {
        guard let view = webView, !stopped else { return }
        let previous = navigationTask
        previous?.cancel()
        generation += 1
        let sequence = generation
        pageError = nil
        progress = 0
        loading = true
        navigationTask = Task {
            await previous?.value
            defer {
                if sequence == generation {
                    navigationTask = nil
                    loading = view.isLoading
                }
            }
            do {
                let next = try origin(for: destination)
                try await select(next, sequence: sequence)
                try checkActive(sequence: sequence)
                currentNavigation = action(view)
            } catch {
                if !stopped, !Task.isCancelled, sequence == generation, !(error is CancellationError) {
                    if view.backForwardList.currentItem == nil { retryURL = requestedGETURL }
                    if let port = destination.port, let failure = error as? NWError, case .posix(.EADDRINUSE) = failure {
                        pageError = PageError(message: L(.browserPortInUse(port)))
                    } else {
                        pageError = PageError(message: Self.errorMessage(for: error, destination: destination))
                    }
                }
                // Nothing was started. A load the page begins later is not this request.
                if sequence == generation { requestedGETURL = nil }
            }
        }
    }

    static func errorMessage(for error: Error, destination: URL) -> String {
        guard (error as? URLError)?.code == .unsupportedURL,
              let host = destination.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              ["localhost", "127.0.0.1", "::1"].contains(host), (destination.port ?? 0) == 0 else {
            return error.localizedDescription
        }
        return L("browser.localhost.port.hint")
    }

    private func origin(for destination: URL) throws -> BrowserLoopbackOrigin? {
        try BrowserLoopbackOrigin(displayURL(destination))
    }

    private func select(_ next: BrowserLoopbackOrigin?, sequence: Int) async throws {
        try checkActive(sequence: sequence)
        guard next != selected else { return }
        guard let next, let view = webView, let defaultRules else {
            restoreDefaultRules()
            return
        }
        // Keep the displayed page's grants while preparing the next port. A stop
        // during the asynchronous bind or rule compilation leaves that page usable.
        let holder = UUID()
        do {
            try await gateway.prepareLoopback(next, for: holder)
            try checkActive(sequence: sequence)
            let rules = try await compileRules(origin: next)
            try checkActive(sequence: sequence)
            restoreDefaultRules()
            let controller = view.configuration.userContentController
            controller.add(rules)
            controller.remove(defaultRules)
            localRules = rules
            selected = next
            pagePortHolder = holder
        } catch {
            gateway.releaseLoopback(for: holder)
            throw error
        }
    }

    func setPort(_ port: UInt16, allowed: Bool, on page: BrowserLoopbackOrigin) async throws {
        guard portSettingsOrigin == page, port > 0, port != page.port, !updatingPorts,
              let view = webView, let oldRules = localRules else { throw CancellationError() }
        if additionalPorts.contains(port) == allowed { return }
        let sequence = generation
        let holder = portHolders[port] ?? UUID()
        var next = Set(additionalPorts)
        updatingPorts = true
        defer { updatingPorts = false }
        do {
            if allowed {
                next.insert(port)
                portHolders[port] = holder
                try await gateway.prepareLoopback(page.replacingPort(with: port), for: holder)
            } else {
                next.remove(port)
            }
            try checkActive(sequence: sequence)
            let ports = next.sorted()
            let rules = try await compileRules(origin: page, ports: ports)
            try checkActive(sequence: sequence)
            guard portSettingsOrigin == page else { throw CancellationError() }
            let controller = view.configuration.userContentController
            controller.add(rules)
            controller.remove(oldRules)
            localRules = rules
            additionalPorts = ports
            await portRequests.update(page: page, ports: ports, in: view)
            if !allowed, portHolders[port] == holder {
                portHolders.removeValue(forKey: port)
                gateway.releaseLoopback(for: holder)
                // Cookie-authenticated WebSockets and resource loads can share a
                // listener across tabs. Replacing this document closes its own clients.
                if portSettingsOrigin == page { view.reload() }
            }
        } catch {
            if allowed, portHolders[port] == holder {
                portHolders.removeValue(forKey: port)
                gateway.releaseLoopback(for: holder)
            }
            if let failure = error as? NWError, case .posix(.EADDRINUSE) = failure {
                throw NSError(domain: NSURLErrorDomain, code: URLError.cannotConnectToHost.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: L(.browserPortInUse(Int(port)))])
            }
            throw error
        }
    }

    private func restoreDefaultRules() {
        if let localRules, let defaultRules, let controller = webView?.configuration.userContentController {
            controller.add(defaultRules)
            controller.remove(localRules)
        }
        localRules = nil
        selected = nil
        if let pagePortHolder { gateway.releaseLoopback(for: pagePortHolder) }
        pagePortHolder = nil
        if let view = webView { portRequests.reset(in: view) }
        additionalPorts = []
        for holder in portHolders.values { gateway.releaseLoopback(for: holder) }
        portHolders.removeAll()
    }

    private func checkActive(sequence: Int? = nil) throws {
        try Task.checkCancellation()
        guard session.allowed, !stopped, sequence == nil || sequence == generation else { throw CancellationError() }
    }

    private func compileRules(origin: BrowserLoopbackOrigin?, ports: [UInt16] = []) async throws -> WKContentRuleList {
        let suffix = localRules?.identifier == ruleID + "-local" ? "-local-extra" : "-local"
        let id = ruleID + (origin == nil ? "-default" : suffix)
        let list = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: id, encodedContentRuleList: try BrowserContentRules.encoded(allow: origin, ports: ports))
        if stopped {
            try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: id)
            throw CancellationError()
        }
        guard let list else { throw URLError(.cannotDecodeContentData) }
        return list
    }

    private func observe(_ view: WKWebView) {
        // WebKit delivers the events in order, on the UI thread.
        func observation<Value>(_ path: KeyPath<WKWebView, Value>) -> NSKeyValueObservation {
            view.observe(path) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.updatePageState() }
            }
        }
        observations = [observation(\.url), observation(\.title), observation(\.isLoading), observation(\.estimatedProgress),
                        observation(\.canGoBack), observation(\.canGoForward)]
        // The address bar reads WebKit's verdict on the connection when it draws its icon.
        func redraw<Value>(_ path: KeyPath<WKWebView, Value>) -> NSKeyValueObservation {
            view.observe(path) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.objectWillChange.send() }
            }
        }
        observations += [redraw(\.serverTrust), redraw(\.hasOnlySecureContent)]
        #if os(iOS)
        observations.append(redraw(\.underPageBackgroundColor))
        #endif
    }

    private func updatePageState() {
        guard let view = webView, !stopped else { return }
        // WebKit moves its history position when a traversal starts and can leave it there
        // if that page never commits. Its own URL names the displayed page once nothing is
        // loading, and during a load only after the commit.
        if let item = view.backForwardList.currentItem, let shown = view.url,
           !view.isLoading || (!uncommitted && shown == item.url) {
            let destination = displayURL(shown)
            if url != destination || title != view.title {
                url = destination
                title = view.title
                pageDidChange?()
            }
        }
        let preparing = navigationTask?.isCancelled == false
        loading = view.isLoading || preparing
        progress = preparing ? 0 : view.estimatedProgress
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
    }

    private func displayURL(_ url: URL) -> URL {
        guard let selected, selected.port == selected.defaultPort else { return url }
        let qualified = Self.restoringLocalPort(in: url)
        return (try? BrowserLoopbackOrigin(qualified)) == selected ? qualified : url
    }

    // WebKit drops default ports from localhost URLs. Bookmarks, history and new tabs
    // must retain the explicit port required to authorize their own forward.
    static func restoringLocalPort(in url: URL) -> URL {
        guard url.port == nil, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.port = scheme == "https" ? 443 : 80
        guard let qualified = parts.url, (try? BrowserLoopbackOrigin(qualified)) != nil else { return url }
        return qualified
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard view === webView, !stopped, session.allowed, let target = action.request.url else { return .cancel }
        if action.shouldPerformDownload {
            if action.targetFrame?.isMainFrame != false {
                pageError = PageError(message: L("browser.download.unsupported"), keepsTypedAddress: false)
            }
            return .cancel
        }
        if let frame = action.targetFrame, !frame.isMainFrame,
           ["about", "blob", "data"].contains(target.scheme?.lowercased()) { return .allow }
        guard BrowserAddress.isWebURL(target) else { return .cancel }
        do {
            let subframe = action.targetFrame?.isMainFrame == false
            let defaultPort = target.scheme?.lowercased() == "https" ? UInt16(443) : 80
            let destination = subframe && additionalPorts.contains(defaultPort) ? Self.restoringLocalPort(in: target) : target
            if let requested = try origin(for: destination), requested != selected,
               !(subframe && requested.host == portSettingsOrigin?.host && requested.secure == portSettingsOrigin?.secure &&
                    additionalPorts.contains(requested.port)) {
                if action.targetFrame?.isMainFrame != false {
                    pageError = PageError(message: L("browser.localhost.port.hint"))
                }
                return .cancel
            }
            // A redirect cannot authorize a local port. On departure remove the exception,
            // including for subresources and WebSockets, before allowing the next page.
            if action.targetFrame?.isMainFrame == true, selected != nil, try origin(for: target) == nil {
                try await select(nil, sequence: generation)
            }
        } catch {
            if action.targetFrame?.isMainFrame != false {
                pageError = PageError(message: Self.errorMessage(for: error, destination: target))
            }
            return .cancel
        }
        if action.targetFrame == nil {
            if action.navigationType == .linkActivated {
                var request = action.request
                request.url = displayURL(target)
                openLinkInNewTab?(request)
            }
            return .cancel
        }
        // A traversal moves the history position before its page commits.
        if action.navigationType == .backForward, action.targetFrame?.isMainFrame == true { uncommitted = true }
        return .allow
    }

    // The same decision WebKit makes without a delegate, plus a notice for the main frame.
    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.canShowMIMEType {
            // 204 and 205 end the same way as a file WebKit cannot show, and are not one.
            if view === webView, !stopped, response.isForMainFrame {
                let status = (response.response as? HTTPURLResponse)?.statusCode
                responseAccepted = status != 204 && status != 205
            }
            return .allow
        }
        if view === webView, !stopped, response.isForMainFrame {
            pageError = PageError(message: L("browser.download.unsupported"), keepsTypedAddress: false)
        }
        return .cancel
    }

    func webView(_ view: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else { return (.performDefaultHandling, nil) }
        guard view === webView, !stopped, session.allowed else { return (.cancelAuthenticationChallenge, nil) }
        // Only normal proxied origins can use imported CAs. Loopback must still match the exact gateway pin.
        if (try? BrowserLoopbackOrigin.isLoopbackHost(space.host)) == false {
            guard let original = space.serverTrust, let authorities = gateway.authorities,
                  let validated = await authorities.validatedTrust(original, host: space.host) else {
                return (.performDefaultHandling, nil)
            }
            guard view === webView, !stopped, session.allowed else { return (.cancelAuthenticationChallenge, nil) }
            return (.useCredential, URLCredential(trust: validated))
        }
        guard let selected, selected.secure,
              let port = UInt16(exactly: space.port), port == selected.port || additionalPorts.contains(port),
              space.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased() == selected.host else {
            return (.performDefaultHandling, nil)
        }
        guard let pinned = gateway.pinnedLoopbackCertificate(for: selected.replacingPort(with: port)),
              let trust = space.serverTrust, let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              SecCertificateCopyData(leaf) as Data == SecCertificateCopyData(pinned) as Data else { return (.cancelAuthenticationChallenge, nil) }
        guard SecTrustSetAnchorCertificates(trust, [pinned] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard view === webView, !stopped else { return }
        uncommitted = true
        responseAccepted = false
        // A navigation the page started replaces the one the user requested,
        // unless that request is still being prepared and will replace it in turn.
        if navigation !== currentNavigation, navigationTask == nil { requestedGETURL = nil }
        currentNavigation = navigation
        pageError = nil
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error, in: view, navigation: navigation)
    }

    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        guard view === webView, !stopped else { return }
        #if os(iOS)
        view.underPageBackgroundColor = nil
        #endif
        uncommitted = false
        responseAccepted = false
        guard currentNavigation == nil || navigation === currentNavigation else { return }
        pageError = nil
        // A request still being prepared has not reached WebKit and keeps its address.
        if navigationTask == nil { requestedGETURL = nil }
        retryURL = nil
        updatePageState()
        portDiscovery.committed(in: view)
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error, in: view, navigation: navigation)
    }

    private func report(_ error: Error, in view: WKWebView, navigation: WKNavigation?) {
        let reason = error as NSError
        guard !stopped, view === webView, currentNavigation == nil || currentNavigation === navigation else { return }
        uncommitted = false
        let refused = responseAccepted
        responseAccepted = false
        // This navigation is over, even when the page itself stopped it. A request
        // still being prepared has not reached WebKit and keeps its address.
        let requested = requestedGETURL
        if navigationTask == nil { requestedGETURL = nil }
        guard !(reason.domain == NSURLErrorDomain && reason.code == NSURLErrorCancelled) else { return }
        if reason.domain == "WebKitErrorDomain", reason.code == 102 {
            // WebKit accepted the response and then could not show it, such as a PDF in this tab.
            if refused { pageError = PageError(message: L("browser.download.unsupported"), keepsTypedAddress: false) }
            return
        }
        if webView?.backForwardList.currentItem == nil { retryURL = requested }
        pageError = PageError(message: reason.localizedDescription, certificate: BrowserCertificate(error: reason))
    }
}

/// WebKit's proxy bypasses loopback URLs. Block such subresources as well as navigations,
/// allowing the typed top-level origin and the exact HTTP/WS ports granted to that page.
/// WebKit's URL parser canonicalizes non-decimal, short and IPv4-in-IPv6 literals.
enum BrowserContentRules {
    static func encoded(allow origin: BrowserLoopbackOrigin?, ports: [UInt16] = []) throws -> String {
        let prefix = #"^[a-z][a-z0-9+.-]*://([^/@]*@)?"#
        let hosts = [
            #"([^/?@:]+\.)?localhost\.?"#, #"localhost\.localdomain\.?"#,
            #"127\.[0-9.]+"#, #"0\.[0-9.]+"#,
            #"\[::1\]"#, #"\[::\]"#, #"\[::(ffff:)?7f[0-9a-f][0-9a-f]:[0-9a-f]+\]"#,
            #"\[::ffff:[0-9a-f]?[0-9a-f]:[0-9a-f]+\]"#
        ]
        var rules: [[String: Any]] = hosts.map { host in
            ["trigger": ["url-filter": prefix + host + "[:/]"], "action": ["type": "block"]]
        }
        if let origin {
            let host = origin.host == "::1" ? #"\[::1\]"# : origin.host.replacingOccurrences(of: ".", with: #"\."#)
            func authority(_ port: UInt16) -> String { host + (port == origin.defaultPort ? "(:\(port))?" : ":\(port)") + "/" }
            let top = "^" + origin.scheme + "://" + authority(origin.port)
            for port in [origin.port] + ports {
                for scheme in [origin.scheme, origin.secure ? "wss" : "ws"] {
                    rules.append(["trigger": ["url-filter": "^" + scheme + "://" + authority(port),
                                              "if-top-url": [top]],
                                  "action": ["type": "ignore-previous-rules"]])
                }
            }
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }
}
