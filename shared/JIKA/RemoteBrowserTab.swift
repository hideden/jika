import Combine
import Foundation
import Network
import WebKit

@MainActor
final class RemoteBrowserTabs: ObservableObject {
    @Published private(set) var tabs: [RemoteBrowserTab]
    @Published private(set) var selectedTab: RemoteBrowserTab

    private let session: BrowserTunnelSession
    private let gateway: BrowserLocalGateway
    private var permissionObserver: AnyCancellable?
    private var stopped = false

    init(session: BrowserTunnelSession) {
        self.session = session
        gateway = BrowserLocalGateway(tunnel: session)
        let first = RemoteBrowserTab(session: session, gateway: gateway)
        tabs = [first]
        selectedTab = first
        configure(first)
        permissionObserver = session.$allowed.dropFirst().sink { [weak self] allowed in
            if !allowed { self?.stop() }
        }
        gateway.onFailure = { [weak self] error in self?.stop(error: error) }
    }

    func start() async { await selectedTab.start() }

    func select(_ tab: RemoteBrowserTab) {
        guard !stopped, tabs.contains(where: { $0 === tab }) else { return }
        selectedTab = tab
    }

    @discardableResult
    func addTab() -> RemoteBrowserTab {
        guard !stopped else { return selectedTab }
        let tab = RemoteBrowserTab(session: session, gateway: gateway)
        configure(tab)
        tabs.append(tab)
        selectedTab = tab
        Task { await tab.start() }
        return tab
    }

    func close(_ tab: RemoteBrowserTab) {
        guard !stopped, let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        if tabs.count == 1 { addTab() }
        tabs.remove(at: index)
        if selectedTab === tab { selectedTab = tabs[min(index, tabs.count - 1)] }
        tab.stop()
    }

    private func configure(_ tab: RemoteBrowserTab) {
        tab.openLinkInNewTab = { [weak self] request in
            guard let self, !stopped else { return }
            addTab().load(request)
        }
    }

    func stop(error: Error? = nil) {
        guard !stopped else { return }
        stopped = true
        permissionObserver = nil
        for tab in tabs { tab.stop(error: error) }
        gateway.stop()
    }
}

/// Each tab owns its WebView, content rules and navigation history. WebKit's data
/// store and proxy are shared only with sibling tabs on the same connection.
@MainActor
final class RemoteBrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate {
    let id = UUID()
    @Published private(set) var webView: WKWebView?
    @Published private(set) var url: URL?
    @Published private(set) var title: String?
    @Published private(set) var loading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var errorText: String?

    private let session: BrowserTunnelSession
    private let gateway: BrowserLocalGateway
    fileprivate var openLinkInNewTab: ((URLRequest) -> Void)?
    private var startup: Task<Void, Never>?
    private var pendingRequest: URLRequest?
    private let ruleID = "JIKA-browser-" + UUID().uuidString
    private var defaultRules: WKContentRuleList?
    private var localRules: WKContentRuleList?
    private var selected: BrowserLoopbackOrigin?
    private var navigationTask: Task<Void, Never>?
    private var generation = 0
    private var stopped = false
    private var observations: [NSKeyValueObservation] = []

    fileprivate init(session: BrowserTunnelSession, gateway: BrowserLocalGateway) {
        self.session = session
        self.gateway = gateway
        super.init()
    }

    func start() async {
        guard session.allowed, !stopped, webView == nil else { return }
        if let startup { return await startup.value }
        let task = Task {
            do {
                try await gateway.startProxy()
                try checkActive()
                let rules = try await compileRules(origin: nil)
                try checkActive()
                let configuration = Self.configuration(store: gateway.store, rules: rules)
                defaultRules = rules
                let view = WKWebView(frame: .zero, configuration: configuration)
                view.navigationDelegate = self
                webView = view
                observe(view)
                if let request = pendingRequest {
                    pendingRequest = nil
                    load(request)
                }
            } catch {
                if !stopped { errorText = error.localizedDescription }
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
        guard !stopped else { return }
        stopped = true
        if let error { errorText = error.localizedDescription }
        openLinkInNewTab = nil
        startup?.cancel()
        startup = nil
        pendingRequest = nil
        generation += 1
        navigationTask?.cancel()
        navigationTask = nil
        restoreDefaultRules()
        observations.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
        gateway.releaseLoopback(for: id)
        for suffix in ["-default", "-local"] {
            WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID + suffix) { _ in }
        }
    }

    func navigate(_ input: String) {
        navigate(BrowserAddress.destination(for: input))
    }

    func navigate(_ destination: URL?) {
        guard let destination, BrowserAddress.isWebURL(destination) else {
            errorText = L("browser.url.invalid")
            return
        }
        load(URLRequest(url: destination))
    }

    fileprivate func load(_ request: URLRequest) {
        guard !stopped, let destination = request.url else { return }
        guard webView != nil else {
            pendingRequest = request
            return
        }
        prepare(destination) { $0.load(request) }
    }

    func traverse(forward: Bool) {
        guard let view = webView,
              let item = forward ? view.backForwardList.forwardItem : view.backForwardList.backItem else { return }
        prepare(Self.restoringLocalPort(in: item.url)) { $0.go(to: item) }
    }

    func reload() {
        guard let destination = webView?.url else { return }
        prepare(destination) { $0.reload() }
    }

    private func prepare(_ destination: URL, action: @escaping (WKWebView) -> Void) {
        guard let view = webView, !stopped else { return }
        let previous = navigationTask
        previous?.cancel()
        generation += 1
        let sequence = generation
        errorText = nil
        navigationTask = Task {
            await previous?.value
            do {
                let next = try origin(for: destination)
                try await select(next, sequence: sequence)
                try checkActive(sequence: sequence)
                action(view)
            } catch {
                if !stopped, sequence == generation, !(error is CancellationError) {
                    if let port = destination.port, let failure = error as? NWError, case .posix(.EADDRINUSE) = failure {
                        errorText = L(.browserPortInUse(port))
                    } else {
                        errorText = error.localizedDescription
                    }
                }
            }
        }
    }

    private func origin(for destination: URL) throws -> BrowserLoopbackOrigin? {
        try BrowserLoopbackOrigin(displayURL(destination))
    }

    private func select(_ next: BrowserLoopbackOrigin?, sequence: Int) async throws {
        try checkActive(sequence: sequence)
        if let next, next == selected { return }
        // Install the deny rules before retiring the listener that owned the old port.
        restoreDefaultRules()
        try await gateway.prepareLoopback(next, for: id)
        try checkActive(sequence: sequence)
        guard let next, let view = webView, let defaultRules else { return }
        let rules = try await compileRules(origin: next)
        try checkActive(sequence: sequence)
        let controller = view.configuration.userContentController
        controller.add(rules)
        controller.remove(defaultRules)
        localRules = rules
        selected = next
    }

    private func restoreDefaultRules() {
        if let localRules, let defaultRules, let controller = webView?.configuration.userContentController {
            controller.add(defaultRules)
            controller.remove(localRules)
        }
        localRules = nil
        selected = nil
    }

    private func checkActive(sequence: Int? = nil) throws {
        try Task.checkCancellation()
        guard session.allowed, !stopped, sequence == nil || sequence == generation else { throw CancellationError() }
    }

    private func compileRules(origin: BrowserLoopbackOrigin?) async throws -> WKContentRuleList {
        let id = ruleID + (origin == nil ? "-default" : "-local")
        let list = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: id, encodedContentRuleList: try BrowserContentRules.encoded(allow: origin))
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
    }

    private func updatePageState() {
        guard let view = webView, !stopped else { return }
        url = view.url.map(displayURL)
        title = view.title
        loading = view.isLoading
        progress = view.estimatedProgress
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
    }

    private func displayURL(_ url: URL) -> URL {
        guard let selected, selected.port == 80 else { return url }
        let qualified = Self.restoringLocalPort(in: url)
        return (try? BrowserLoopbackOrigin(qualified)) == selected ? qualified : url
    }

    // WebKit drops :80 from localhost URLs. Bookmarks, history and new tabs
    // must retain the explicit port required to authorize their own forward.
    private static func restoringLocalPort(in url: URL) -> URL {
        guard url.port == nil, url.scheme?.lowercased() == "http",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.port = 80
        guard let qualified = parts.url, (try? BrowserLoopbackOrigin(qualified)) != nil else { return url }
        return qualified
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard view === webView, !stopped, session.allowed, let target = action.request.url,
              !action.shouldPerformDownload else { return .cancel }
        if let frame = action.targetFrame, !frame.isMainFrame,
           ["about", "blob", "data"].contains(target.scheme?.lowercased()) { return .allow }
        guard BrowserAddress.isWebURL(target) else { return .cancel }
        do {
            if let requested = try origin(for: target), requested != selected {
                if action.targetFrame?.isMainFrame != false {
                    errorText = L("browser.localhost.port.hint")
                }
                return .cancel
            }
            // A redirect cannot authorize a local port. On departure remove the exception,
            // including for subresources and WebSockets, before allowing the next page.
            if action.targetFrame?.isMainFrame == true, selected != nil, try origin(for: target) == nil {
                try await select(nil, sequence: generation)
            }
        } catch {
            if action.targetFrame?.isMainFrame != false { errorText = error.localizedDescription }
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
        return .allow
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    private func report(_ error: Error) {
        let reason = error as NSError
        guard !stopped, !(reason.domain == NSURLErrorDomain && reason.code == NSURLErrorCancelled),
              !(reason.domain == "WebKitErrorDomain" && reason.code == 102) else { return }
        errorText = error.localizedDescription
    }
}

/// WebKit's proxy bypasses loopback URLs. Block such subresources as well as navigations,
/// opening only the typed HTTP origin and its ws: counterpart for its own top-level page.
/// WebKit's URL parser canonicalizes non-decimal, short and IPv4-in-IPv6 literals.
enum BrowserContentRules {
    static func encoded(allow origin: BrowserLoopbackOrigin?) throws -> String {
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
            let authority = host + (origin.port == 80 ? "(:80)?" : ":\(origin.port)") + "/"
            for scheme in ["http", "ws"] {
                rules.append(["trigger": ["url-filter": "^" + scheme + "://" + authority,
                                          "if-top-url": ["^http://" + authority]],
                              "action": ["type": "ignore-previous-rules"]])
            }
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }
}
