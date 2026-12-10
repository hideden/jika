import WebKit
import XCTest
@testable import JIKA

@MainActor
final class BrowserPortDiscoveryTests: XCTestCase {
    private final class Navigation: NSObject, WKNavigationDelegate {
        let discovery: BrowserPortDiscovery
        var finished = 0
        init(_ discovery: BrowserPortDiscovery) { self.discovery = discovery }
        func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) { discovery.committed(in: view) }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { finished += 1 }
    }

    func testLocalPageSuggestsOnlyReferencedSameHostPortsAndStartsFreshOnNavigation() async throws {
        let site = try BrowserPageTestServer(), blocked = try BrowserPageTestServer()
        try await site.start()
        defer { site.stop() }
        try await blocked.start()
        defer { blocked.stop() }
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(site.port)/"))
        site.html = """
            <!doctype html><title>Ports</title><a href="http://127.0.0.1:3101/start">Start</a>
            <a href="/same-port">Same port</a><a href="http://localhost:3110/alias">Alias</a>
            <a href="https://127.0.0.1:3111/">TLS</a><a href="http://example.invalid:3112/">External</a>
            """
        let id = UUID().uuidString
        let lists = try XCTUnwrap(WKContentRuleListStore.default())
        defer { lists.removeContentRuleList(forIdentifier: id) { _ in } }
        let rules = try await lists.compileContentRuleList(forIdentifier: id,
                                                          encodedContentRuleList: BrowserContentRules.encoded(allow: BrowserLoopbackOrigin(origin)))
        let config = RemoteBrowserTab.configuration(store: .nonPersistent(), rules: try XCTUnwrap(rules))
        var ports: [UInt16] = []
        let discovery = BrowserPortDiscovery { ports = $0 }
        discovery.install(in: config.userContentController)
        let view = WKWebView(frame: .zero, configuration: config)
        let navigation = Navigation(discovery)
        view.navigationDelegate = navigation
        view.load(URLRequest(url: origin))
        try await waitUntil { navigation.finished == 1 && ports == [3101] }
        _ = try await view.callAsyncJavaScript("""
            const anchor = document.createElement('a');
            document.body.append(anchor);
            anchor.href = 'http://127.0.0.1:3102/dynamic';
            fetch(new Request('http://127.0.0.1:3103/api', {signal: AbortSignal.abort()})).catch(() => {});
            const xhr = new XMLHttpRequest();
            xhr.open('GET', new URL('http://127.0.0.1:3104/api'));
            new WebSocket('ws://127.0.0.1:' + blockedPort + '/socket');
            """, arguments: ["blockedPort": Int(blocked.port)], in: nil, contentWorld: .page)
        let expected = [3101, 3102, 3103, 3104, blocked.port].sorted()
        try await waitUntil { ports == expected }
        XCTAssertTrue(blocked.paths.isEmpty)
        _ = try await view.evaluateJavaScript("""
            for (let i = 0; i < 40; i++) {
                const a = document.createElement('a');
                a.href = 'http://127.0.0.1:' + (4000 + i) + '/link';
                document.body.append(a);
            }
            """)
        try await waitUntil { ports.count == BrowserPortDiscovery.limit }

        site.html = "<!doctype html><title>Next</title>"
        view.load(URLRequest(url: origin.appendingPathComponent("next")))
        try await waitUntil { navigation.finished == 2 && ports.isEmpty }
        view.loadHTMLString("<a href='http://127.0.0.1:3200/no'>No</a>", baseURL: nil)
        try await waitUntil { navigation.finished == 3 }
        XCTAssertTrue(ports.isEmpty)
    }

    func testSecureLocalPagesAreObservedLikePlainOnes() throws {
        for address in ["https://localhost:2345/", "https://127.0.0.1:8443/", "http://[::1]:3000/", "http://localhost:3000/a"] {
            try XCTAssertTrue(BrowserPortDiscovery.isLocalPage(XCTUnwrap(URL(string: address))), address)
        }
        for address in ["https://example.com/", "https://a.localhost:2345/", "file:///x", "about:blank"] {
            try XCTAssertFalse(BrowserPortDiscovery.isLocalPage(XCTUnwrap(URL(string: address))), address)
        }
        XCTAssertFalse(BrowserPortDiscovery.isLocalPage(nil))
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                return try XCTUnwrap(condition() ? () : nil, "Timed out waiting for port discovery", line: line)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
