import Foundation
import WebKit

@MainActor
final class BrowserPortRequests: NSObject, WKScriptMessageHandler {
    private let name = "jikaPorts" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var userScript: WKUserScript?
    private weak var view: WKWebView?
    private var register: ((UUID, BrowserLoopbackOrigin, BrowserLoopbackOrigin, String, String) -> Void)?

    func attach(to view: WKWebView, register: @escaping (UUID, BrowserLoopbackOrigin, BrowserLoopbackOrigin, String, String) -> Void) {
        self.view = view
        self.register = register
        view.configuration.userContentController.add(self, contentWorld: .page, name: name)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === view, message.frameInfo.isMainFrame,
              let body = message.body as? [String: String], let rawID = body["id"], let id = UUID(uuidString: rawID),
              let target = body["url"].flatMap(URL.init(string:)), let destination = try? BrowserLoopbackOrigin(RemoteBrowserTab.restoringLocalPort(in: target)),
              let parts = URLComponents(url: target, resolvingAgainstBaseURL: false), parts.user == nil, parts.password == nil,
              let method = body["method"], !method.isEmpty, method.utf8.count <= 64,
              method.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }),
              !["CONNECT", "TRACE", "TRACK"].contains(method.uppercased()) else { return }
        let frameOrigin = message.frameInfo.securityOrigin
        var source = URLComponents()
        source.scheme = frameOrigin.protocol
        source.host = frameOrigin.host == "::1" ? "[::1]" : frameOrigin.host
        source.port = frameOrigin.port == 0 ? (frameOrigin.protocol == "https" ? 443 : 80) : frameOrigin.port
        guard let address = source.url, let page = try? BrowserLoopbackOrigin(address) else { return }
        let path = (parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath) + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        register?(id, page, destination, method, path)
    }

    func update(page: BrowserLoopbackOrigin, ports: [UInt16], in view: WKWebView) async {
        removeScript(from: view)
        let source = script(page: page, ports: ports)
        if !ports.isEmpty {
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            view.configuration.userContentController.addUserScript(script)
            userScript = script
        }
        _ = try? await view.evaluateJavaScript(source)
    }

    func reset(in view: WKWebView) {
        guard userScript != nil else { return }
        removeScript(from: view)
        view.evaluateJavaScript("window.\(name)?.([])") { _, _ in }
    }

    private func removeScript(from view: WKWebView) {
        guard let userScript else { return }
        let controller = view.configuration.userContentController
        let remaining = controller.userScripts.filter { $0 !== userScript }
        controller.removeAllUserScripts()
        for script in remaining { controller.addUserScript(script) }
        self.userScript = nil
    }

    // WebKit omits HttpOnly cookies from anonymous fetch/XHR and all CORS
    // preflights. The single-use ticket is stripped before forwarding. WebKit
    // still performs the exchange, including Origin checks and cookie policy.
    private func script(page: BrowserLoopbackOrigin, ports: [UInt16]) -> String {
        let portList = ports.map(String.init).joined(separator: ",")
        return """
        (() => {
            if (location.origin !== "\(page.webOrigin)") return;
            if (window.\(name)) { window.\(name)([\(portList)]); return; }
            let ports = new Set([\(portList)]);
            Object.defineProperty(window, "\(name)", {value: items => { ports = new Set(items); }});
            const handler = window.webkit.messageHandlers.\(name);
            const pending = new WeakMap(), xhrTargets = new WeakMap();
            const xhrResponseURL = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, "responseURL").get;
            function originalResponseURL(response, target) {
                if (response.url !== target.url) return response;
                const clone = response.clone;
                Object.defineProperties(response, {
                    url: {configurable: true, value: target.ticket.url},
                    clone: {configurable: true, writable: true, value: function() {
                        return originalResponseURL(Reflect.apply(clone, this, arguments), target);
                    }}
                });
                return response;
            }
            function route(input, method) {
                let url;
                try { url = new URL(input, document.baseURI); } catch { return; }
                if (url.protocol !== location.protocol || url.hostname !== location.hostname ||
                    url.username || url.password || !ports.has(Number(url.port || \(page.defaultPort)))) return;
                const id = crypto.randomUUID();
                url.hash = "";
                const original = url.href;
                const suffix = (original.includes("?") ? "&" : "?") + "\(BrowserPortTicket.queryKey)=" + id;
                return {url: original + suffix, ticket: {id, url: original, method}};
            }
            const nativeFetch = window.fetch;
            window.fetch = function(input, init) {
                const isRequest = input instanceof Request;
                const target = route(isRequest ? input.url : input, init?.method || (isRequest ? input.method : "GET"));
                if (!target) return Reflect.apply(nativeFetch, this, arguments);
                if (isRequest) {
                    return (async () => {
                        const request = new Request(input, init);
                        const options = {
                            method: request.method, headers: request.headers, credentials: request.credentials,
                            mode: request.mode, cache: request.cache, redirect: request.redirect, referrer: request.referrer,
                            referrerPolicy: request.referrerPolicy, integrity: request.integrity,
                            keepalive: request.keepalive, signal: request.signal
                        };
                        // Passing Request as RequestInit supplies a ReadableStream body,
                        // which WebKit cannot upload. A Blob preserves its bytes and MIME type.
                        if (request.body) options.body = await request.blob();
                        request.signal.throwIfAborted();
                        target.ticket.method = request.method;
                        handler.postMessage(target.ticket);
                        return originalResponseURL(await Reflect.apply(nativeFetch, this, [target.url, options]), target);
                    })();
                }
                target.ticket.method = normalizeMethod(target.ticket.method);
                handler.postMessage(target.ticket);
                return Reflect.apply(nativeFetch, this, [target.url, init]).then(response => originalResponseURL(response, target));
            };
            function normalizeMethod(method) {
                const value = String(method), upper = value.toUpperCase();
                return ["DELETE","GET","HEAD","OPTIONS","POST","PUT"].includes(upper) ? upper : value;
            }
            const open = XMLHttpRequest.prototype.open, send = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, url, ...rest) {
                pending.delete(this); xhrTargets.delete(this);
                const target = route(url, normalizeMethod(method));
                if (!target) return Reflect.apply(open, this, arguments);
                const result = Reflect.apply(open, this, [method, target.url, ...rest]);
                pending.set(this, target.ticket);
                xhrTargets.set(this, target);
                if (!Object.hasOwn(this, "responseURL")) {
                    Object.defineProperty(this, "responseURL", {configurable: true, get() {
                        const url = Reflect.apply(xhrResponseURL, this, []);
                        const target = xhrTargets.get(this);
                        return target && url === target.url ? target.ticket.url : url;
                    }});
                }
                return result;
            };
            XMLHttpRequest.prototype.send = function() {
                const ticket = pending.get(this);
                if (ticket) { handler.postMessage(ticket); pending.delete(this); }
                return Reflect.apply(send, this, arguments);
            };
        })()
        """
    }
}
