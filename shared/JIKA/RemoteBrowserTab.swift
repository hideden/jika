import Combine
import Foundation
import Network
import WebKit

/// Holds one private WebKit data store and its loopback listeners for the lifetime of the tab.
/// The WebRTC transport has its own, unrelated WebView and script environment.
@MainActor
final class RemoteBrowserTab: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var webView: WKWebView?
    @Published private(set) var url: URL?
    @Published private(set) var loading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var errorText: String?

    private let session: BrowserTunnelSession
    private let gateway: BrowserLocalGateway
    private let store = WKWebsiteDataStore.nonPersistent()
    private let ruleID = "JIKA-browser-" + UUID().uuidString
    private var defaultRules: WKContentRuleList?
    private var localRules: WKContentRuleList?
    private var selected: BrowserLoopbackOrigin?
    private var navigationTask: Task<Void, Never>?
    private var generation = 0
    private var stopped = false
    private var observations: [NSKeyValueObservation] = []
    private var permissionObserver: AnyCancellable?

    init(session: BrowserTunnelSession) {
        self.session = session
        gateway = BrowserLocalGateway(tunnel: session)
        super.init()
        permissionObserver = session.$allowed.dropFirst().sink { [weak self] allowed in
            if !allowed { self?.stop() }
        }
        gateway.onFailure = { [weak self] error in
            self?.errorText = error.localizedDescription
            self?.stop()
        }
    }

    func start() async {
        guard session.allowed, !stopped, webView == nil else { return }
        do {
            store.proxyConfigurations = [try await gateway.startProxy()]
            let rules = try await compileRules(origin: nil)
            try checkActive()
            let configuration = Self.configuration(store: store, rules: rules)
            defaultRules = rules
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.navigationDelegate = self
            webView = view
            observe(view)
        } catch {
            if !stopped { errorText = error.localizedDescription }
            gateway.stop()
        }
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

    func stop() {
        guard !stopped else { return }
        stopped = true
        permissionObserver = nil
        generation += 1
        navigationTask?.cancel()
        navigationTask = nil
        restoreDefaultRules()
        observations.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
        gateway.stop()
        for suffix in ["-default", "-local"] {
            WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleID + suffix) { _ in }
        }
    }

    func navigate(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else {
            errorText = L("HTTPまたはHTTPSのURLを入力してください。")
            return
        }
        var address = text
        if !text.contains("://") {
            let lower = text.lowercased()
            let host = lower.split(separator: "/").first ?? ""
            let loopback = host.hasPrefix("localhost:") || host.hasPrefix("127.0.0.1:") || host.hasPrefix("[::1]:")
            address = (loopback ? "http://" : "https://") + text
        }
        guard let destination = URL(string: address), isWebURL(destination) else {
            errorText = L("HTTPまたはHTTPSのURLを入力してください。")
            return
        }
        prepare(destination) { $0.load(URLRequest(url: destination)) }
    }

    func traverse(forward: Bool) {
        guard let view = webView,
              let item = forward ? view.backForwardList.forwardItem : view.backForwardList.backItem else { return }
        prepare(item.url) { $0.go(to: item) }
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
                try await select(next, for: destination, sequence: sequence)
                try checkActive(sequence: sequence)
                action(view)
            } catch {
                if !stopped, sequence == generation, !(error is CancellationError) {
                    if let port = destination.port, let failure = error as? NWError, case .posix(.EADDRINUSE) = failure {
                        errorText = L("この端末ではポート\(port)が使用中のため、転送を開始できません。")
                    } else {
                        errorText = error.localizedDescription
                    }
                }
            }
        }
    }

    private func origin(for destination: URL) throws -> BrowserLoopbackOrigin? {
        // WebKit canonicalizes http://localhost:80/ to http://localhost/.
        if destination.scheme?.lowercased() == "http", destination.port == nil,
           let selected, selected.port == 80, destination.host(percentEncoded: false)?.lowercased() == selected.host {
            return selected
        }
        return try BrowserLoopbackOrigin(destination)
    }

    private func select(_ next: BrowserLoopbackOrigin?, for destination: URL, sequence: Int) async throws {
        try checkActive(sequence: sequence)
        if let next, next == selected { return }
        // Install the deny rules before retiring the listener that owned the old port.
        restoreDefaultRules()
        try await gateway.prepareLoopback(for: destination, cookieStore: store.httpCookieStore)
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
        observations = [observation(\.url), observation(\.isLoading), observation(\.estimatedProgress),
                        observation(\.canGoBack), observation(\.canGoForward)]
    }

    private func updatePageState() {
        guard let view = webView, !stopped else { return }
        url = view.url
        loading = view.isLoading
        progress = view.estimatedProgress
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
    }

    private func isWebURL(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased()) && url.host != nil && url.user == nil && url.password == nil
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard view === webView, !stopped, session.allowed, let target = action.request.url,
              !action.shouldPerformDownload else { return .cancel }
        if let frame = action.targetFrame, !frame.isMainFrame,
           ["about", "blob", "data"].contains(target.scheme?.lowercased()) { return .allow }
        guard isWebURL(target) else { return .cancel }
        do {
            if let requested = try origin(for: target), requested != selected {
                if action.targetFrame?.isMainFrame != false {
                    errorText = L("このlocalhostを開くには、ポート番号を含むURLをアドレス欄に入力してください。")
                }
                return .cancel
            }
            // A redirect cannot authorize a local port. On departure remove the exception,
            // including for subresources and WebSockets, before allowing the next page.
            if action.targetFrame?.isMainFrame == true, selected != nil, try origin(for: target) == nil {
                try await select(nil, for: target, sequence: generation)
            }
        } catch {
            if action.targetFrame?.isMainFrame != false { errorText = error.localizedDescription }
            return .cancel
        }
        if action.targetFrame == nil {
            if action.navigationType == .linkActivated { view.load(action.request) }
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
