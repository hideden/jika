#if os(macOS)
import AppKit
import CryptoKit
import WebKit
import XCTest
@testable import JIKA

// Optional test, compiled in an isolated copy of the JIKA macOS test target.
final class SignalingInteropTests: XCTestCase {
    @MainActor func testNode() async throws { try await exercise("node") }
    @MainActor func testWorker() async throws { try await exercise("cloudflare") }

    private func start(_ backend: String, room: String, port: Int? = nil) throws -> (Process, Pipe, URL) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = root.appendingPathComponent("test-node").resolvingSymlinksInPath()
        process.currentDirectoryURL = root.appendingPathComponent("jika-signaling").resolvingSymlinksInPath()
        process.arguments = ["test/loopback.js", backend, room] + (port.map { [String($0)] } ?? [])
        process.standardInput = input
        process.standardOutput = output
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(),
                               "HOME": NSHomeDirectory(), "WRANGLER_SEND_METRICS": "false"]
        try process.run()
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: line), url.host == "127.0.0.1", url.scheme == "ws", url.port != nil else {
            if process.isRunning { process.terminate() }
            throw URLError(.cannotConnectToHost)
        }
        return (process, input, url)
    }

    @MainActor func testReconnectAfterWorkerRestart() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let room = SignalSocket.encode(key.publicKey.rawRepresentation)
        let (server, input, url) = try start("cloudflare", room: room)
        defer { if server.isRunning { server.terminate() } }
        var ready = 0
        var retried = false
        let listener = Task { @MainActor in
            try await MacSignalListener.run(endpoint: url, key: key, peers: [], changed: { state in
                if state == .listening { ready += 1 }
                if state == .retrying { retried = true }
            }, handle: { _, _, _ in nil })
        }
        defer { listener.cancel() }
        let firstLimit = ContinuousClock.now + .seconds(6)
        while ready == 0 && ContinuousClock.now < firstLimit { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(ready, 1)
        try input.fileHandleForWriting.close()
        server.waitUntilExit()
        XCTAssertEqual(server.terminationStatus, 0)
        let (fresh, newInput, sameURL) = try start("cloudflare", room: room, port: url.port)
        defer { if fresh.isRunning { fresh.terminate() } }
        XCTAssertEqual(url, sameURL)
        let retryLimit = ContinuousClock.now + .seconds(12)
        while ready < 2 && ContinuousClock.now < retryLimit { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(retried)
        XCTAssertEqual(ready, 2)
        listener.cancel()
        try await listener.value
        try newInput.fileHandleForWriting.close()
        fresh.waitUntilExit()
        XCTAssertEqual(fresh.terminationStatus, 0)
    }

    @MainActor func testListenerAfterIdleAndReplacement() async throws {
        let mac = Curve25519.Signing.PrivateKey(), phone = Curve25519.Signing.PrivateKey()
        let room = SignalSocket.encode(mac.publicKey.rawRepresentation)
        let peer = SignalSocket.encode(phone.publicKey.rawRepresentation)
        let (server, input, url) = try start("cloudflare", room: room)
        defer { if server.isRunning { server.terminate() } }
        // Wire-shaped fixture for testing the listener only. The transport tests below
        // exercise the actual encrypted envelopes and the direct data channel.
        let fixture = "PLS1." + Data(repeating: 3, count: 180).base64EncodedString()
        var ready = 0, retried = 0, stopped = false
        let listener = Task { @MainActor in
            try await MacSignalListener.run(endpoint: url, key: mac, peers: [peer], changed: { state in
                if state == .listening { ready += 1 }
                if state == .retrying { retried += 1 }
                if state == .stopped { stopped = true }
            }, handle: { sender, token, ack in
                guard sender == peer, token == fixture else { return nil }
                try await ack()
                return fixture
            })
        }
        defer { listener.cancel() }
        let firstLimit = ContinuousClock.now + .seconds(6)
        while ready == 0 && ContinuousClock.now < firstLimit { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(ready, 1)
        // Exceed both the initial alarm delay and the listener's first 50–70 s ping.
        try await Task.sleep(for: .seconds(82))
        var received = false
        let result = try await SignalSocket.exchange(endpoint: url, room: room, signal: fixture,
                                                     key: phone, onAck: { received = true })
        XCTAssertTrue(received)
        XCTAssertEqual(result, fixture)
        XCTAssertEqual(ready, 1)
        XCTAssertEqual(retried, 0)
        let other = try SignalSocket(endpoint: url, room: room)
        defer { other.close() }
        try await other.listen(key: mac, peers: [])
        let replacementLimit = ContinuousClock.now + .seconds(4)
        while !stopped && ContinuousClock.now < replacementLimit { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(stopped)
        XCTAssertEqual(retried, 0)
        listener.cancel()
        _ = await listener.result
        other.close()
        try input.fileHandleForWriting.close()
        server.waitUntilExit()
        XCTAssertEqual(server.terminationStatus, 0)
    }

    @MainActor private func exercise(_ backend: String) async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let room = SignalSocket.encode(hostKey.publicKey.rawRepresentation)
        let sender = SignalSocket.encode(clientKey.publicKey.rawRepresentation)
        let (process, input, url) = try start(backend, room: room)
        defer { if process.isRunning { process.terminate() } }

        let suite = "JIKA.signaling.test." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        func identity() throws -> PairingIdentity {
            let bytes = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: bytes, defaults: preferences, now: Date.init)
        }
        let receiver = try identity(), caller = try identity()
        try receiver.pair(with: caller.pairingCode)
        try caller.pair(with: receiver.pairingCode)

        let host = try SignalSocket(endpoint: url, room: room)
        defer { host.close() }
        try await host.listen(key: hostKey, peers: [sender])
        try await host.ping()
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        let mac = Transport(), phone = Transport()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = try XCTUnwrap(window.contentView)
        window.orderBack(nil)
        defer { window.close() }
        for web in [phone.webView, mac.webView] {
            web.frame = NSRect(x: 0, y: 0, width: 96, height: 80)
            container.addSubview(web)
        }
        let connected = expectation(description: "Direct UDP on both peers")
        connected.expectedFulfillmentCount = 2
        let fromPhone = expectation(description: "Direct client message after server exit")
        let fromMac = expectation(description: "Direct Mac reply after server exit")
        var gotMac = false, gotPhone = false
        mac.onEvent = { event in
            switch event {
            case .connected where !gotMac: gotMac = true; connected.fulfill()
            case .message("hello"): fromPhone.fulfill()
            case .failed(let reason): XCTFail(reason)
            default: break
            }
        }
        phone.onEvent = { event in
            switch event {
            case .connected where !gotPhone: gotPhone = true; connected.fulfill()
            case .message("world"): fromMac.fulfill()
            case .failed(let reason): XCTFail(reason)
            default: break
            }
        }

        let sdp = try await phone.createOffer(stunURL: stun.url)
        let offer = try caller.makeOffer(sdp: sdp, to: receiver.fingerprint)
        let client = try SignalSocket(endpoint: url, room: room)
        defer { client.close() }
        try await client.offer(offer.token, key: clientKey)
        let message = try await host.nextOffer()
        XCTAssertEqual(message.key, sender)
        let parsed = try receiver.readOffer(message.signal, from: caller.fingerprint)
        XCTAssertEqual(parsed.sdp, sdp)
        XCTAssertEqual(parsed.id, offer.id)
        XCTAssertThrowsError(try receiver.readOffer(message.signal))
        try await host.acknowledge(message.id)
        let responseSDP = try await mac.createAnswer(sdp: parsed.sdp, stunURL: stun.url)
        let answer = try receiver.makeAnswer(sdp: responseSDP, for: parsed.id)
        try await host.answer(answer, for: message.id)
        var ack = false
        let result = try await client.nextAnswer { ack = true }
        XCTAssertTrue(ack)
        let verifiedSDP = try caller.readAnswer(result, for: offer.id)
        XCTAssertEqual(verifiedSDP, responseSDP)
        XCTAssertThrowsError(try caller.readAnswer(result, for: offer.id))
        host.close()
        client.close()
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        guard !process.isRunning else { return XCTFail("Server did not exit") }

        // The signaling process is gone before applying the answer and sending any user data.
        try await phone.acceptAnswer(sdp: verifiedSDP)
        await fulfillment(of: [connected], timeout: 20)
        let stats = try await phone.connectionStatistics()
        XCTAssertTrue(stats.hasDirectUDPCandidatePair)
        try await phone.send("hello")
        try await mac.send("world")
        await fulfillment(of: [fromPhone, fromMac], timeout: 5)
        // Like JIKA's own direct-channel test, finish observing before deliberate
        // teardown. Closing one peer can surface an SCTP abort on the other.
        phone.onEvent = nil
        mac.onEvent = nil
        await phone.close()
        await mac.close()
    }
}
#endif
