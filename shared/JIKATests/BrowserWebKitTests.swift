import CryptoKit
import Network
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class BrowserWebKitTests: XCTestCase {
    #if os(iOS)
    func testBackdropFollowsNestedAppThemeAndFallsBackToWebKit() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.isLockdownModeEnabled = true
        BrowserPageBackdrop.install(in: config.userContentController)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 382, height: 586), configuration: config)
        controller.view.addSubview(view)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        func waitForBackground(_ expected: [Int]) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while true {
                // WebKit can return a different UIColor color space with the same RGB values.
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
                if view.underPageBackgroundColor.getRed(&r, green: &g, blue: &b, alpha: nil),
                   [r, g, b].map({ Int(($0 * 255).rounded()) }) == expected { return }
                guard ContinuousClock.now < deadline else {
                    return XCTFail("Expected \(expected), got \(String(describing: view.underPageBackgroundColor))")
                }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        view.loadHTMLString("""
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
              html, body { margin:0; height:100%; background:white }
              main { height:100%; background:#1a1d21 }
              @media (orientation: landscape) { main { background:#202428 } }
              .light main { background:#eef2ff }
              .mixed main { background:transparent }
              .mixed div { height:45%; background:#103050 }
              .mixed footer { height:45%; background:#607080 }
            </style>
            <main><div></div><footer></footer></main>
            """, baseURL: nil)
        try await waitForBackground([26, 29, 33])
        XCTAssertTrue(BrowserPageBackdrop.isDark(view.underPageBackgroundColor))
        view.frame.size = CGSize(width: 867, height: 577)
        try await waitForBackground([32, 36, 40])
        _ = try await view.evaluateJavaScript("document.body.className = 'light'")
        try await waitForBackground([238, 242, 255])
        XCTAssertFalse(BrowserPageBackdrop.isDark(view.underPageBackgroundColor))
        _ = try await view.evaluateJavaScript("document.body.className = 'mixed'")
        try await waitForBackground([255, 255, 255])
    }
    #endif

    func testUserAgentChangesAcrossTabsAndPersists() async throws {
        let suite = "BrowserWebKitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = BrowserPreferences(defaults: defaults)
        let first = WKWebView()
        func pageUserAgent(_ title: String) async throws -> String {
            first.loadHTMLString("<title>\(title)</title>", baseURL: nil)
            let deadline = ContinuousClock.now + .seconds(8)
            while await contentTitle(first) != title {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(20))
            }
            let value = try await first.evaluateJavaScript("navigator.userAgent")
            return try XCTUnwrap(value as? String)
        }
        let original = try await pageUserAgent("Original")
        let binding = preferences.bindUserAgent(to: first)
        XCTAssertEqual(preferences.userAgent, .system)
        preferences.userAgent = .safari
        let desktop = try await pageUserAgent("Desktop")
        XCTAssertEqual(desktop, first.customUserAgent)
        XCTAssertTrue(desktop.contains("Macintosh"))
        XCTAssertTrue(first.customUserAgent?.contains("Version/26.0 Safari/") == true)
        let second = WKWebView()
        let secondBinding = preferences.bindUserAgent(to: second)
        defer { binding.cancel(); secondBinding.cancel() }
        XCTAssertEqual(second.customUserAgent, first.customUserAgent)
        preferences.userAgent = .mobileSafari
        XCTAssertEqual(BrowserPreferences(defaults: defaults).userAgent, .mobileSafari)
        XCTAssertEqual(second.customUserAgent, first.customUserAgent)
        let ua = try await pageUserAgent("Mobile")
        XCTAssertEqual(ua, first.customUserAgent)
        XCTAssertTrue(ua.contains("iPhone"))
        XCTAssertTrue(ua.contains("Mobile/"))
        preferences.userAgent = .system
        let restored = try await pageUserAgent("Restored")
        XCTAssertEqual(restored, original)
        XCTAssertEqual(second.customUserAgent, first.customUserAgent)
        XCTAssertEqual(BrowserPreferences(defaults: defaults).userAgent, .system)
    }

    func testFindOnPageSearchesVisibleTextAndClearsOnTabChange() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 500), configuration: config)
        view.loadHTMLString("<title>Find fixture</title><p>北海道</p><p>北海道</p>", baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(8)
        while await contentTitle(view) != "Find fixture" {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let search = BrowserPageFind()
        func checkResult(_ expected: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while search.matchFound == nil {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(search.matchFound, expected)
        }
        search.present(in: view)
        search.query = "北海道"
        try await checkResult(true)
        search.find(backwards: true)
        try await checkResult(true)
        search.find()
        try await checkResult(true)
        search.query = "九州"
        try await checkResult(false)
        search.query = "北海道"
        let nextTab = WKWebView(frame: .zero, configuration: config)
        search.present(in: nextTab)
        XCTAssertTrue(search.isPresented)
        XCTAssertTrue(search.query.isEmpty)
        XCTAssertNil(search.matchFound)
        search.close()
        XCTAssertFalse(search.isPresented)
    }

    func testAddressBarPreservesWebAndLocalAddresses() throws {
        let cases = [
            (" https://example.com:8443/wiki?q=jika ", "https://example.com:8443/wiki?q=jika"),
            ("example.com/path", "https://example.com/path"),
            ("example.com/a b", "https://example.com/a%20b"),
            ("例え.jp", "https://xn--r8jz45g.jp"),
            ("localhost:3000/app", "http://localhost:3000/app"),
            ("localhost:3000/My Page", "http://localhost:3000/My%20Page"),
            ("127.0.0.1:4321", "http://127.0.0.1:4321"),
            ("[::1]:3000", "http://[::1]:3000"),
            ("2001:db8::42", "https://[2001:db8::42]"),
            ("192.168.1.10:8080", "https://192.168.1.10:8080"),
            ("buildbox:8443/path", "https://buildbox:8443/path"),
            ("http://buildbox", "http://buildbox")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(try XCTUnwrap(BrowserAddress.destination(for: input)).absoluteString, expected, input)
        }
    }

    func testAddressBarSearchPreservesTheWholeQuery() throws {
        for input in ["JIKA", "今日の天気", "mac 操作", "C++", "A+B & 100% #1", "example.com 検索語",
                      "site:example.com JIKA", "how to open https://example.com"] {
            let url = try XCTUnwrap(BrowserAddress.destination(for: " " + input + " "))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.host, "www.google.com", input)
            XCTAssertEqual(parts.scheme, "https")
            XCTAssertEqual(parts.path, "/search")
            XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "q", value: input)])
            XCTAssertFalse(try XCTUnwrap(parts.percentEncodedQuery).contains("+"))
        }
    }

    func testAddressBarDoesNotSendUnsupportedURLsOrCredentialsToSearch() {
        for input in ["  ", "https://", "http://bad host", "https://user:pass@example.com", "user:pass@example.com", "user:p w@example.com",
                      "file:///private/path", "data:text/plain,private text", "javascript:alert(1)", "ftp://example.com"] {
            XCTAssertNil(BrowserAddress.destination(for: input), input)
        }
    }

    func testClearCacheAndWebsiteDataOnlyAffectTheSelectedMac() async throws {
        let first = UUID(), second = UUID()
        let cleanup = try XCTUnwrap(UserDefaults(suiteName: "JIKA.BrowserWebKitTests.Cleanup"))
        BrowserWebsiteStore.resumeRemoval(in: cleanup)
        addTeardownBlock { @MainActor in
            for id in [first, second] {
                // WebKit can retain an empty profile until its network process exits.
                // Wipe the test data now and use the app's durable retry for profile removal.
                await BrowserWebsiteData.all.clear(from: BrowserWebsiteStore.dataStore(for: id))
                BrowserWebsiteStore.retire(id, defaults: cleanup)
            }
        }
        let server = try BrowserPageTestServer()
        defer { server.stop() }
        try await server.start()
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))
        let ruleID = "jika-test-" + UUID().uuidString
        let ruleStore = try XCTUnwrap(WKContentRuleListStore.default())
        defer { ruleStore.removeContentRuleList(forIdentifier: ruleID) { _ in } }
        let encoded = try BrowserContentRules.encoded(allow: BrowserLoopbackOrigin(origin))
        let compiled = try await ruleStore.compileContentRuleList(forIdentifier: ruleID, encodedContentRuleList: encoded)
        let rules = try XCTUnwrap(compiled)

        func openPage(for id: UUID) async throws -> WKWebView {
            let configuration = RemoteBrowserTab.configuration(store: BrowserWebsiteStore.dataStore(for: id), rules: rules)
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.load(URLRequest(url: origin))
            let deadline = ContinuousClock.now + .seconds(8)
            while await contentTitle(view) != "Test Page" {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(30))
            }
            return view
        }

        func saveSiteData(for id: UUID, value: String) async throws -> WKWebView {
            let view = try await openPage(for: id)
            let cookie = try XCTUnwrap(HTTPCookie.cookies(withResponseHeaderFields: [
                "Set-Cookie": "login=\(value); Max-Age=3600; Path=/; HttpOnly"
            ], for: origin).first)
            let store = view.configuration.websiteDataStore
            XCTAssertTrue(store.isPersistent)
            XCTAssertTrue(cookie.isHTTPOnly)
            await store.httpCookieStore.setCookie(cookie)
            server.cachedAsset = value
            let asset = try await view.callAsyncJavaScript("""
                localStorage.setItem('account', value);
                return await (await fetch('/cached-asset')).text();
                """, arguments: ["value": value], in: nil, contentWorld: .page)
            XCTAssertEqual(asset as? String, value)
            // A completed fetch can still be in WebKit's pending disk write queue.
            // Only /cached-asset is cacheable in this fresh, isolated data store.
            let deadline = ContinuousClock.now + .seconds(10)
            while await store.dataRecords(ofTypes: [WKWebsiteDataTypeDiskCache]).isEmpty {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(50))
            }
            return view
        }

        func readSiteData(in view: WKWebView) async throws -> [String] {
            defer { withExtendedLifetime(view) {} }
            let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
            let data = try await view.callAsyncJavaScript("""
                const asset = await (await fetch('/cached-asset', {cache: 'force-cache'})).text();
                return [localStorage.getItem('account') || '', asset];
                """, arguments: [:], in: nil, contentWorld: .page)
            let storage = try XCTUnwrap(data as? [String])
            return [cookies.first { $0.name == "login" }?.value ?? ""] + storage
        }

        let firstPage = try await saveSiteData(for: first, value: "first")
        let secondPage = try await saveSiteData(for: second, value: "second")
        server.cachedAsset = "updated"
        let beforeClear = try await readSiteData(in: firstPage)
        XCTAssertEqual(beforeClear, ["first", "first", "first"])

        await BrowserWebsiteData.cache.clear(from: firstPage.configuration.websiteDataStore)
        let afterCacheClear = try await readSiteData(in: openPage(for: first))
        XCTAssertEqual(afterCacheClear, ["first", "first", "updated"])
        let otherMac = try await readSiteData(in: secondPage)
        XCTAssertEqual(otherMac, ["second", "second", "second"])

        server.cachedAsset = "updated again"
        await BrowserWebsiteData.all.clear(from: secondPage.configuration.websiteDataStore)
        let afterDataClear = try await readSiteData(in: openPage(for: second))
        XCTAssertEqual(afterDataClear, ["", "", "updated again"])
        let stillSignedIn = try await firstPage.evaluateJavaScript("localStorage.getItem('account')")
        XCTAssertEqual(stillSignedIn as? String, "first")
    }

    func testPageCanFetchOnlyItsForwardedLoopbackOrigin() async throws {
        let allowed = try BrowserPageTestServer()
        let local = try BrowserPageTestServer()
        defer { allowed.stop(); local.stop() }
        try await allowed.start()
        try await local.start()
        let destination = URL(string: "http://127.0.0.1:\(allowed.port)/")!
        allowed.redirect = URL(string: "http://127.0.0.1:\(local.port)/unexpected")!
        let origin = try XCTUnwrap(BrowserLoopbackOrigin(destination))
        let id = "jika-test-" + UUID().uuidString
        let ruleStore = try XCTUnwrap(WKContentRuleListStore.default())
        defer { ruleStore.removeContentRuleList(forIdentifier: id) { _ in } }
        let result = try await ruleStore.compileContentRuleList(forIdentifier: id,
                                                                  encodedContentRuleList: BrowserContentRules.encoded(allow: origin))
        let view = WKWebView(frame: .zero, configuration: RemoteBrowserTab.configuration(
            store: .nonPersistent(), rules: try XCTUnwrap(result)))
        view.load(URLRequest(url: destination))
        let deadline = ContinuousClock.now + .seconds(8)
        while await contentTitle(view) != "Test Page" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let title = await contentTitle(view)
        XCTAssertEqual(title, "Test Page")
        let capabilities = try await view.evaluateJavaScript("[typeof RTCPeerConnection, typeof WebTransport]")
        XCTAssertEqual(capabilities as? [String], ["undefined", "undefined"])
        let message = try await BrowserPageTestServer.liveMessage(in: view)
        XCTAssertEqual(message, BrowserPageTestServer.livePayload)
        let script = """
        const ok = (await fetch('/allowed')).status;
        const deniedHosts = ['127.0.0.1', '127.1', '[::ffff:127.0.0.1]', 'localhost.', 'localhost'];
        const denied = deniedHosts.map(host => fetch('http://' + host + ':' + port + '/unexpected',
            {mode: 'no-cors'}).catch(() => null));
        denied.push(fetch('/redirect', {mode: 'no-cors'}).catch(() => null));
        denied.push(new Promise(resolve => {
            const ws = new WebSocket('ws://127.0.0.1:' + port + '/socket');
            ws.onerror = () => resolve(); ws.onclose = () => resolve();
        }));
        await Promise.race([Promise.all(denied), new Promise(resolve => setTimeout(resolve, 1500))]);
        return ok;
        """
        let response = try await view.callAsyncJavaScript(script, arguments: ["port": Int(local.port)],
                                                           in: nil, contentWorld: .page)
        XCTAssertEqual(response as? Int, 200)
        XCTAssertTrue(allowed.paths.contains("/allowed"))
        XCTAssertTrue(allowed.paths.contains("/live"))
        XCTAssertTrue(allowed.paths.contains("/redirect"))
        XCTAssertTrue(local.paths.isEmpty, "Unexpected direct viewer requests: \(local.paths)")
    }

    private func contentTitle(_ view: WKWebView) async -> String? {
        try? await view.evaluateJavaScript("document.title") as? String
    }
}

@MainActor
final class BrowserPageTestServer {
    static let livePayload = "JIKA live reload"
    let listener: NWListener
    var port: UInt16 { listener.port!.rawValue }
    var paths: [String] = []
    var receivedForwardingCredential = false
    var redirect: URL?
    var cachedAsset = ""
    var beforeResponse: ((String) async -> Void)?
    var corsOrigin: String?
    var corsMethods: [String] = []
    var corsBodies: [String] = []
    var receivedPortTicket = false
    var html = "<!doctype html><title>Test Page</title>"

    init(host: NWEndpoint.Host = .ipv4(.loopback), parameters: NWParameters = .tcp) throws {
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in await self?.respond(connection) }
        }
        listener.start(queue: .main)
        let deadline = ContinuousClock.now + .seconds(5)
        while listener.state != .ready && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard listener.state == .ready else { throw URLError(.timedOut) }
    }

    func stop() { listener.cancel() }

    static func liveMessage(in view: WKWebView) async throws -> String {
        let script = """
        return await new Promise((resolve, reject) => {
            const socket = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/live');
            const timer = setTimeout(() => { socket.close(); reject(new Error('WebSocket timeout')); }, 5000);
            socket.onmessage = event => { clearTimeout(timer); resolve(event.data); };
            socket.onerror = () => { clearTimeout(timer); reject(new Error('WebSocket connection failed')); };
        });
        """
        let value = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        return try XCTUnwrap(value as? String)
    }

    private func respond(_ connection: NWConnection) async {
        let socket = BrowserSocket(connection)
        defer { socket.close() }
        do {
            try await socket.start()
            let reader = BrowserHTTPReader()
            let head = try await reader.through(Data("\r\n\r\n".utf8), maximum: 8192, from: socket)
            let headers = String(decoding: head, as: UTF8.self)
            receivedForwardingCredential = receivedForwardingCredential || headers.contains(BrowserLoopbackGrant.cookiePrefix)
            let parts = headers.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2 else { return }
            let path = String(parts[1])
            paths.append(path)
            await beforeResponse?(path)
            receivedPortTicket = receivedPortTicket || path.contains(BrowserPortTicket.queryKey)
            if path == "/live" {
                try await sendLiveMessage(headers: headers, socket: socket)
                return
            }
            let reply: String
            if path == "/redirect", let redirect {
                reply = "HTTP/1.1 302 Found\r\nLocation: \(redirect.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if path.hasPrefix("/cors"), let corsOrigin {
                corsMethods.append(String(parts[0]))
                if parts[0] == "POST" {
                    let lengthField = headers.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    guard let lengthField, let size = Int(lengthField.dropFirst("content-length:".count)
                        .trimmingCharacters(in: .whitespaces)), (0...4096).contains(size) else { throw URLError(.badServerResponse) }
                    var body = reader.pending
                    while body.count < size {
                        guard let next = try await socket.read(maximum: size - body.count) else { throw URLError(.networkConnectionLost) }
                        body.append(next)
                    }
                    corsBodies.append(String(decoding: body.prefix(size), as: UTF8.self))
                }
                let content = parts[0] == "OPTIONS" ? "" : "remote API"
                reply = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: \(corsOrigin)\r\nAccess-Control-Allow-Methods: GET, POST\r\nAccess-Control-Allow-Headers: Content-Type\r\nContent-Length: \(content.utf8.count)\r\nConnection: close\r\n\r\n\(content)"
            } else if path == "/no-content" {
                reply = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
            } else if path.hasSuffix(".pdf") {
                let content = "%PDF-1.4\n%%EOF\n"
                reply = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nContent-Type: application/pdf\r\nContent-Length: \(content.utf8.count)\r\nConnection: close\r\n\r\n\(content)"
            } else if path == "/cached-asset" {
                reply = "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=3600, immutable\r\nContent-Type: text/plain\r\nContent-Length: \(cachedAsset.utf8.count)\r\nConnection: close\r\n\r\n\(cachedAsset)"
            } else {
                reply = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            }
            try await socket.write(Data(reply.utf8))
            try await socket.finishWriting()
        } catch {}
    }

    private func sendLiveMessage(headers: String, socket: BrowserSocket) async throws {
        let fields = headers.components(separatedBy: "\r\n").compactMap { line -> [Substring]? in
            let field = line.split(separator: ":", maxSplits: 1)
            return field.count == 2 ? field : nil
        }
        guard let key = fields.first(where: { $0[0].lowercased() == "sec-websocket-key" })?[1] else {
            throw URLError(.badServerResponse)
        }
        let challenge = key.trimmingCharacters(in: .whitespaces) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let accept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        var bytes = Data(response.utf8)
        let payload = Data(Self.livePayload.utf8)
        bytes.append(contentsOf: [0x81, UInt8(payload.count)])
        bytes.append(payload)
        bytes.append(contentsOf: [0x88, 0])
        try await socket.write(bytes)
        try await socket.finishWriting()
    }
}
