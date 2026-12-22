import AppKit
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class MacTURNTests: XCTestCase {
    private let urls = ["turn:example.org:3478?transport=udp", "turns:example.org:443?transport=tcp"]
    private let secret = "jika-loopback-fixture"

    private func preferences() throws -> UserDefaults {
        let name = "JIKA.turn.tests." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testCustomDraftSeparatesProviderCredentials() throws {
        var draft = TURNSettingsDraft(configuration: .cloudflare(keyID: " key_ID \n", secret: " token "))
        XCTAssertEqual(try draft.configuration(), .cloudflare(keyID: "key_ID", secret: "token"))
        draft.provider = .custom
        draft.addresses = urls.joined(separator: ",\n  ")
        XCTAssertThrowsError(try draft.configuration())
        draft.secret = secret
        let rest = try draft.configuration()
        XCTAssertEqual(rest, .sharedSecret(urls: urls, secret: secret))
        XCTAssertEqual(try TURNSettingsDraft(configuration: rest).configuration(), rest)
        draft.authentication = .fixed
        XCTAssertThrowsError(try draft.configuration())
        draft.username = "alice"
        draft.password = " local password "
        let fixed = try draft.configuration()
        XCTAssertEqual(fixed, .fixed(TURNServer(urls: urls, username: "alice", credential: " local password ")))
        XCTAssertEqual(try TURNSettingsDraft(configuration: fixed).configuration(), fixed)
    }

    func testOnlySwitchAndRevisionAreInPreferences() throws {
        let prefs = try preferences()
        let store = MacTURNStore(defaults: prefs)
        XCTAssertFalse(store.enabled)
        XCTAssertNil(try store.load())
        let config = MacTURNConfiguration.sharedSecret(urls: urls, secret: secret)
        try store.save(config, enabled: true)
        XCTAssertEqual(try MacTURNStore(defaults: prefs).load(), config)
        XCTAssertTrue(store.enabled)
        let revision = store.revision
        XCTAssertThrowsError(try store.save(.cloudflare(keyID: "../bad", secret: secret), enabled: true))
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(try store.load(), config)
        for value in prefs.dictionaryRepresentation().values {
            XCTAssertFalse(String(describing: value).contains(secret))
            XCTAssertFalse(String(describing: value).contains(urls[0]))
        }
        store.disable()
        XCTAssertFalse(store.enabled)
        XCTAssertNotEqual(store.revision, revision)
        XCTAssertEqual(try store.load(), config)
        try store.save(nil, enabled: false)
        XCTAssertNil(store.revision)
        XCTAssertNil(try store.load())
    }

    func testCloudflareOnlyContactsCredentialEndpointAndParsesTURN() throws {
        let request = try CloudflareTURN.request(keyID: "key-123", secret: "token")
        XCTAssertEqual(request.url?.absoluteString, "https://rtc.live.cloudflare.com/v1/turn/keys/key-123/credentials/generate-ice-servers")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(try JSONDecoder().decode([String: Int].self, from: XCTUnwrap(request.httpBody)), ["ttl": 86400])
        for invalid in ["", "../xyz", "id?x=1", "key%2fmore", "abc\n"] {
            XCTAssertThrowsError(try CloudflareTURN.request(keyID: invalid, secret: "token"))
        }
        XCTAssertThrowsError(try CloudflareTURN.request(keyID: "key", secret: "foo\r\nheader"))
        let response = """
            {"iceServers":[{"urls":["stun:stun.cloudflare.com:3478"]},
            {"urls":["turn:turn.cloudflare.com:3478?transport=udp","turns:turn.cloudflare.com:443?transport=tcp"],
             "username":"user","credential":"temporary"}]}
            """
        let body = Data(response.utf8)
        let server = try CloudflareTURN.parse(body, status: 201)
        XCTAssertEqual(server, TURNServer(urls: ["turn:turn.cloudflare.com:3478?transport=udp",
                                                "turns:turn.cloudflare.com:443?transport=tcp"],
                                          username: "user", credential: "temporary"))
        for status in [301, 401, 403, 404, 429, 500] {
            XCTAssertThrowsError(try CloudflareTURN.parse(body, status: status)) {
                XCTAssertEqual($0 as? TURNError, [401, 403, 404].contains(status) ? .authorization : .unavailable)
            }
        }
        let foreign = response.replacingOccurrences(of: "turn.cloudflare.com", with: "turn.cloudflare.com.example.org")
        XCTAssertThrowsError(try CloudflareTURN.parse(Data(foreign.utf8), status: 200))
        XCTAssertThrowsError(try CloudflareTURN.parse(Data("{}".utf8), status: 200))
        XCTAssertThrowsError(try CloudflareTURN.parse(Data(repeating: 0, count: 16385), status: 200))
    }

    func testStandardTURNRESTCredentials() async throws {
        let rest = MacTURNConfiguration.sharedSecret(urls: urls, secret: secret)
        let server = try await rest.issue(now: Date(timeIntervalSince1970: 1700000000),
                                          nonce: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")))
        XCTAssertEqual(server.username, "1700086400:00000000-0000-0000-0000-000000000001")
        XCTAssertEqual(server.credential, "9LURKw2x2lM5QGqID2Vvy+74IFQ=")
        XCTAssertEqual(server.urls, urls)
    }

    func testGrantRequiresMatchingRegisteredPeerAndOneUsePerStep() async throws {
        let store = MacTURNStore(defaults: try preferences())
        var time = ContinuousClock.now
        let host = MacTURNHost(store: store, now: { time })
        let id = UUID(), request = UUID(), connection = UUID()
        let peer = MacTURNHost.Peer(registration: UUID(), route: .signaling, endpoint: URL(string: "wss://test.invalid"))
        XCTAssertFalse(host.offer(to: peer, id: id))
        try store.save(.sharedSecret(urls: urls, secret: secret), enabled: true)
        for route in [ConnectionRoute.lan, .hotspot, .guest] {
            XCTAssertFalse(host.offer(to: .init(registration: UUID(), route: route, endpoint: nil), id: id))
        }
        XCTAssertTrue(host.offer(to: peer, id: id))
        XCTAssertFalse(host.permits(.request, for: peer, replacing: nil))
        XCTAssertFalse(host.permits(.request, for: peer, replacing: UUID()))
        XCTAssertFalse(host.permits(.connect, for: peer, replacing: id))
        for other in [MacTURNHost.Peer(registration: UUID(), route: peer.route, endpoint: peer.endpoint),
                      .init(registration: peer.registration, route: .apns, endpoint: nil),
                      .init(registration: peer.registration, route: peer.route, endpoint: URL(string: "wss://other.invalid"))] {
            XCTAssertFalse(host.permits(.request, for: other, replacing: id))
        }
        let viewer = try await host.issue(.request, for: peer, replacing: id, next: request)
        XCTAssertNotNil(viewer)
        XCTAssertFalse(host.permits(.request, for: peer, replacing: id))
        XCTAssertFalse(host.permits(.connect, for: peer, replacing: id))
        let receiver = try await host.issue(.connect, for: peer, replacing: request, next: connection)
        XCTAssertNotNil(receiver)
        XCTAssertNotEqual(viewer, receiver)
        XCTAssertFalse(host.permits(.connect, for: peer, replacing: request))
        XCTAssertTrue(host.offer(to: peer, id: id))
        time += .seconds(181)
        XCTAssertFalse(host.permits(.request, for: peer, replacing: id))
        XCTAssertTrue(host.offer(to: peer, id: id))
        host.cancel(registration: peer.registration, id: id)
        XCTAssertFalse(host.permits(.request, for: peer, replacing: id))
        XCTAssertTrue(host.offer(to: peer, id: id))
        store.disable()
        XCTAssertFalse(host.permits(.request, for: peer, replacing: id))
        try store.save(.sharedSecret(urls: urls, secret: secret), enabled: true)
        XCTAssertFalse(host.permits(.request, for: peer, replacing: id))
        XCTAssertTrue(host.offer(to: peer, id: id))
        _ = try await host.issue(.request, for: peer, replacing: id, next: request)
        time += .seconds(91)
        XCTAssertFalse(host.permits(.connect, for: peer, replacing: request))
        XCTAssertTrue(host.offer(to: peer, id: id))
        host.beginDirectAttempt(for: peer.registration)
        XCTAssertFalse(host.permits(.request, for: peer, replacing: id))
    }

    func testFixedPasswordStaysOnHost() async throws {
        let store = MacTURNStore(defaults: try preferences())
        let server = TURNServer(urls: urls, username: "alice", credential: "long-term-password")
        try store.save(.fixed(server), enabled: true)
        let host = MacTURNHost(store: store)
        let peer = MacTURNHost.Peer(registration: UUID(), route: .icloud, endpoint: nil)
        let id = UUID(), request = UUID()
        XCTAssertTrue(host.offer(to: peer, id: id))
        let viewer = try await host.issue(.request, for: peer, replacing: id, next: request)
        XCTAssertNil(viewer)
        XCTAssertEqual(try TURNFallback.readReply(TURNFallback.reply(for: viewer)), .connect(nil))
        let receiver = try await host.issue(.connect, for: peer, replacing: request, next: UUID())
        XCTAssertEqual(receiver, server)
    }

    func testLoopbackCoturnRelay() async throws {
        guard let port = ProcessInfo.processInfo.environment["JIKA_TEST_COTURN_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires a local coturn fixture with TURN REST authentication")
        }
        let config = MacTURNConfiguration.sharedSecret(urls: ["turn:127.0.0.1:\(port)?transport=udp"], secret: secret)
        try await exerciseRelay(host: config.issue(), viewer: config.issue())
    }

    func testLoopbackFixedCoturnAndInvalidPassword() async throws {
        guard let port = ProcessInfo.processInfo.environment["JIKA_TEST_FIXED_TURN_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires a local coturn fixture with a fixed account")
        }
        let urls = ["turn:127.0.0.1:\(port)?transport=udp"]
        let transport = Transport()
        do {
            _ = try await transport.turnDescription(server: TURNServer(urls: urls, username: "jika", credential: "wrong"))
            XCTFail("Server must authenticate the allocation")
        } catch {
            XCTAssertEqual(error as? TURNError, .allocation)
            XCTAssertFalse(error.localizedDescription.contains("wrong"))
        }
        await transport.close()
        let host = TURNServer(urls: urls, username: "jika", credential: "local-fixture")
        try await exerciseRelay(host: host, viewer: nil)
    }

    private func exerciseRelay(host: TURNServer, viewer: TURNServer?) async throws {
        let previousLogID = DebugLogStore.shared.entries.last?.id ?? 0
        let a = Transport(), b = Transport()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for transport in [a, b] {
            transport.webView.frame = window.contentView!.bounds
            window.contentView?.addSubview(transport.webView)
        }
        window.orderFront(nil)
        let connected = expectation(description: "Both WebRTC peers report a selected relay")
        connected.expectedFulfillmentCount = 2
        let message = expectation(description: "Data arrived through TURN")
        for transport in [a, b] {
            var opened = false
            transport.onEvent = { event in
                switch event {
                case .connected(let route) where !opened:
                    opened = true
                    XCTAssertTrue(route.hasPrefix("TURN · "), route)
                    connected.fulfill()
                case .failed(let reason): XCTFail(reason)
                case .message(let value) where value == "through TURN": message.fulfill()
                default: break
                }
            }
        }
        func onlyRelays(_ sdp: String) -> String {
            sdp.components(separatedBy: "\r\n").filter {
                !$0.hasPrefix("a=candidate:") || $0.contains(" typ relay ")
            }.joined(separator: "\r\n")
        }
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        let offer = try await a.turnDescription(server: viewer, stunURL: viewer == nil ? stun.url : nil)
        // For a host-only account, allow the relay to send to the loopback
        // client but withhold the real port to avoid a direct path.
        let remote = viewer == nil ? offer.components(separatedBy: "\r\n").map {
            $0.hasPrefix("a=candidate:") ? "a=candidate:1 1 udp 100 127.0.0.1 47401 typ srflx raddr 0.0.0.0 rport 0" : $0
        }.joined(separator: "\r\n") : onlyRelays(offer)
        let answer = try await b.turnDescription(answering: remote, server: host)
        try await a.acceptAnswer(sdp: onlyRelays(answer))
        await fulfillment(of: [connected], timeout: 18)
        try await a.send("through TURN")
        await fulfillment(of: [message], timeout: 5)
        for transport in [a, b] {
            let stats = try await transport.connectionStatistics()
            XCTAssertTrue(stats.usesTURN)
            XCTAssertFalse(stats.hasDirectUDPCandidatePair)
            if viewer == nil && transport === a { XCTAssertNotEqual(stats.localCandidate?.candidateType, "relay") }
            transport.onEvent = nil
        }
        await a.close()
        await b.close()
        let secrets = [secret, host.credential, viewer?.credential].compactMap { $0 }
        let logs = DebugLogStore.shared.entries.filter { $0.id > previousLogID }
        for entry in logs {
            XCTAssertFalse(secrets.contains(where: { entry.line.contains($0) }), "TURN credential in diagnostics")
        }
    }
}
