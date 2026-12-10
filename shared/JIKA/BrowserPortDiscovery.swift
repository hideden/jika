import WebKit

/// Records same-host HTTP/WebSocket port references in the active local document.
/// Suggestions never open a socket or change WebKit's content rules.
@MainActor
final class BrowserPortDiscovery: NSObject, WKScriptMessageHandler {
    static let limit = 16
    private let world = WKContentWorld.world(name: "JIKA.browser.portDiscovery")
    private let changed: ([UInt16]) -> Void
    private weak var activeView: WKWebView?
    private var revision = 0

    init(changed: @escaping ([UInt16]) -> Void) {
        self.changed = changed
    }

    func install(in controller: WKUserContentController) {
        controller.add(self, contentWorld: world, name: "portsChanged")
        controller.addUserScript(WKUserScript(source: Self.observerScript, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: world))
        controller.addUserScript(WKUserScript(source: Self.networkScript, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true))
    }

    static func isLocalPage(_ url: URL?) -> Bool {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased()) else { return false }
        return ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url.host)
    }

    func committed(in view: WKWebView) {
        reset()
        guard Self.isLocalPage(view.url) else { return }
        activeView = view
        refresh(view)
    }

    func reset() {
        revision += 1
        activeView = nil
        changed([])
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let view = activeView, message.webView === view else { return }
        refresh(view)
    }

    // Messages only signal changes. Reading the live document in our isolated world
    // keeps a delayed message from a previous document from contributing stale ports.
    private func refresh(_ view: WKWebView) {
        revision += 1
        let current = revision
        view.evaluateJavaScript("globalThis.jikaLocalPorts?.() ?? []", in: nil, in: world) { [weak self] result in
            guard let self, revision == current, let values = try? result.get() as? [Int] else { return }
            changed(values.prefix(Self.limit).compactMap(UInt16.init(exactly:)).filter { $0 > 0 }.sorted())
        }
    }

    private static let localPage = """
    ['http:', 'https:'].includes(location.protocol) && ['localhost', '127.0.0.1', '[::1]'].includes(location.hostname)
    """

    private static let candidateFunction = """
    function candidate(value) {
        if (!value) return 0;
        try {
            const url = new URL(value, document.baseURI);
            const secure = location.protocol === 'https:';
            return url.hostname === location.hostname && [location.protocol, secure ? 'wss:' : 'ws:'].includes(url.protocol) &&
                !url.username && !url.password ? Number(url.port || (secure ? 443 : 80)) : 0;
        } catch { return 0; }
    }
    """

    private static let observerScript = """
    (() => {
        if (!(\(localPage))) return;
        const ports = new Set();
        const limit = \(limit);
        const current = Number(location.port || (location.protocol === 'https:' ? 443 : 80));
        globalThis.jikaLocalPorts = () => [...ports];
        let pending = false;
        \(candidateFunction)
        function add(port) {
            if (!Number.isInteger(port) || port <= 0 || port > 65535 ||
                port === current || ports.size >= limit || ports.has(port)) return;
            ports.add(port);
            if (!pending) {
                pending = true;
                queueMicrotask(() => {
                    pending = false;
                    window.webkit.messageHandlers.portsChanged.postMessage(null);
                });
            }
        }
        function record(value) { if (ports.size < limit) add(candidate(value)); }
        const attributes = ['src', 'href', 'action', 'formaction', 'poster', 'srcset', 'data'];
        const selector = attributes.map(key => '[' + key + ']').join(',');
        function element(node) {
            for (const key of attributes) {
                if (key === 'data' && node.localName !== 'object') continue;
                const value = node.getAttribute(key);
                if (!value) continue;
                if (key === 'srcset') {
                    for (const choice of value.split(',')) record(choice.trim().split(/\\s+/, 1)[0]);
                } else record(value);
            }
        }
        const observer = new MutationObserver(records => {
            for (const mutation of records) {
                if (ports.size >= limit) { observer.disconnect(); return; }
                if (mutation.type === 'attributes') element(mutation.target);
                else for (const node of mutation.addedNodes) {
                    if (node.nodeType !== 1) continue;
                    if (node.matches(selector)) element(node);
                    for (const child of node.querySelectorAll(selector)) {
                        if (ports.size >= limit) break;
                        element(child);
                    }
                }
            }
        });
        observer.observe(document, {subtree: true, childList: true, attributes: true, attributeFilter: attributes});
        document.addEventListener('jikaLocalPort', event => add(event.detail));
        // Covers resources discovered by the engine, including stylesheets and dynamic imports.
        if ('PerformanceObserver' in window) {
            new PerformanceObserver(list => {
                for (const entry of list.getEntries()) record(entry.name);
            }).observe({type: 'resource', buffered: true});
        }
    })();
    """

    // Blocked requests may produce no resource timing entry. Observe these API calls
    // at document start, forwarding the page's original receiver, arguments and result.
    private static let networkScript = """
    (() => {
        if (!(\(localPage))) return;
        \(candidateFunction)
        const reported = new Set();
        function report(input) {
            if (reported.size >= \(limit)) return;
            try {
                const value = typeof input === 'string' ? input :
                    input instanceof URL ? input.href : input instanceof Request ? input.url : null;
                const port = candidate(value);
                if (!port || port === Number(location.port || (location.protocol === 'https:' ? 443 : 80)) || reported.has(port)) return;
                reported.add(port);
                document.dispatchEvent(new CustomEvent('jikaLocalPort', {detail: port}));
            } catch {}
        }
        function observeCall(object, key, position) {
            object[key] = new Proxy(object[key], {
                apply(target, receiver, args) {
                    const result = Reflect.apply(target, receiver, args);
                    report(args[position]);
                    return result;
                }
            });
        }
        observeCall(window, 'fetch', 0);
        observeCall(XMLHttpRequest.prototype, 'open', 1);
        window.WebSocket = new Proxy(WebSocket, {
            construct(target, args, newTarget) {
                const socket = Reflect.construct(target, args, newTarget);
                report(socket.url);
                return socket;
            }
        });
    })();
    """
}
