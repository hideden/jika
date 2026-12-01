import CryptoKit
import Network
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class BrowserWebKitTests: XCTestCase {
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

    init(host: NWEndpoint.Host = .ipv4(.loopback)) throws {
        let parameters = NWParameters.tcp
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
            if path == "/live" {
                try await sendLiveMessage(headers: headers, socket: socket)
                return
            }
            let html = "<!doctype html><title>Test Page</title>"
            let reply: String
            if path == "/redirect", let redirect {
                reply = "HTTP/1.1 302 Found\r\nLocation: \(redirect.absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                reply = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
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
