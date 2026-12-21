import XCTest
import WebKit
import Darwin
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import JIKA

final class TransportTests: XCTestCase {
    @MainActor
    func testAddressFallbackRequiresMatchingPublicICEPair() async throws {
        let page = try XCTUnwrap(Bundle.main.url(forResource: "transport", withExtension: "html"))
        let html = try String(contentsOf: page, encoding: .utf8)
        let webView = WKWebView()
        let result = try await webView.callAsyncJavaScript("""
            const local = { id: "l", type: "local-candidate", port: 5010, protocol: "udp", candidateType: "host", foundation: "1" };
            const remote = { id: "r", type: "remote-candidate", port: 5020, protocol: "udp", candidateType: "srflx", priority: 100 };
            const pair = { id: "p", type: "candidate-pair", state: "succeeded", nominated: true, localCandidateId: "l", remoteCandidateId: "r" };
            const icePair = {
                local: { ...local, type: "host", address: "device.local" },
                remote: { ...remote, type: "srflx", address: "192.0.2.1" }
            };
            const ice = { getSelectedCandidatePair: () => icePair };
            const otherCandidates = [];
            window.RTCPeerConnection = class {
                constructor() { this.sctp = { transport: { iceTransport: ice } }; }
                getStats() { return new Map([local, remote, pair, ...otherCandidates].map(item => [item.id, item])); }
                createDataChannel() { return { readyState: "connecting", close() {} }; }
                createOffer() { return new Promise(() => {}); }
                close() {}
            };
            const document = new DOMParser().parseFromString(html, "text/html");
            (0, eval)(document.querySelector("script").textContent);
            window.jika.createOffer(1, {});
            async function addresses() {
                const stats = JSON.parse(await window.jika.connectionStatistics(1));
                if (stats.localCandidate.port !== 5010 || stats.remoteCandidate.port !== 5020) throw Error("Lost candidate port");
                return [stats.localCandidate.address || "", stats.remoteCandidate.address || ""];
            }
            const samples = [await addresses()];
            icePair.remote.port++;
            samples.push(await addresses());
            icePair.remote.port--;
            icePair.local.foundation = "2";
            samples.push(await addresses());
            icePair.local.foundation = local.foundation;
            icePair.remote.address = null;
            samples.push(await addresses());
            local.address = "stats.local";
            samples.push(await addresses());
            ice.getSelectedCandidatePair = () => { throw Error("unavailable"); };
            samples.push(await addresses());
            ice.getSelectedCandidatePair = () => icePair;
            local.address = "redacted-ip.invalid";
            remote.address = "REDACTED-IP.INVALID.";
            icePair.local.address = "device.local.";
            icePair.remote.address = "redacted-ip.invalid";
            samples.push(await addresses());
            icePair.local.address = "Redacted-IP.invalid.";
            icePair.remote.address = "peer.local";
            samples.push(await addresses());
            local.address = "stats.local";
            samples.push(await addresses());
            local.address = remote.address;
            icePair.remote.address = "redacted-ip.invalid";
            samples.push(await addresses());
            local.address = "0.0.0.0";
            remote.address = "[::]";
            icePair.local.address = "::";
            icePair.remote.address = "0:0:0:0:0:0:0:0";
            samples.push(await addresses());
            local.address = "device.local";
            local.ip = "192.0.2.5";
            remote.address = null;
            icePair.local.address = local.address;
            icePair.remote.address = "2001:db8::6";
            samples.push(await addresses());
            icePair.local.address = local.ip;
            samples.push(await addresses());
            icePair.local.address = "192.0.2.99";
            samples.push(await addresses());
            local.address = "192.0.2.11";
            icePair.local.address = local.ip;
            samples.push(await addresses());
            remote.address = "REDACTED-IP.INVALID.";
            remote.ip = "2001:db8::7";
            samples.push(await addresses());
            local.address = "device.local.";
            delete local.ip;
            remote.address = icePair.remote.address = remote.ip;
            delete remote.ip;
            icePair.local.address = "192.0.2.9";
            samples.push(await addresses()); // Missing priority cannot establish correspondence.
            local.priority = icePair.local.priority = 700;
            samples.push(await addresses());
            otherCandidates.push({ ...local, id: "l2", address: "another.local" });
            samples.push(await addresses());
            otherCandidates.pop();
            icePair.remote.address = "2001:db8::8"; // ICE switched pairs after the report.
            samples.push(await addresses());
            remote.address = "peer.local";
            remote.candidateType = icePair.remote.type = "host";
            remote.foundation = icePair.remote.foundation = "2";
            samples.push(await addresses()); // Both names can now be matched independently.
            icePair.local.priority++;
            samples.push(await addresses());
            icePair.local.priority = local.priority;
            delete local.address;
            otherCandidates.push({...local, id:"different", address:"on-same-port.local"});
            samples.push(await addresses()); // Concealed address and two plausible records on the same UDP port.
            window.jika.close(2);
            return samples;
            """, arguments: ["html": html], in: nil, contentWorld: .page)
        let samples = try XCTUnwrap(result as? [[String]])
        XCTAssertEqual(samples, [["device.local", "192.0.2.1"], ["", ""], ["", ""],
                                 ["device.local", ""], ["stats.local", ""], ["stats.local", ""],
                                 ["device.local.", ""], ["", "peer.local"], ["stats.local", "peer.local"],
                                 ["", ""], ["", ""],
                                 ["192.0.2.5", "2001:db8::6"], ["192.0.2.5", "2001:db8::6"],
                                 ["192.0.2.5", ""], ["192.0.2.11", ""], ["192.0.2.11", "2001:db8::7"],
                                 ["device.local.", "2001:db8::7"], ["192.0.2.9", "2001:db8::7"],
                                 ["device.local.", "2001:db8::7"], ["device.local.", "2001:db8::7"],
                                 ["192.0.2.9", "2001:db8::8"], ["device.local.", "peer.local"], ["", "peer.local"]])
    }

    @MainActor
    func testOfferAndAnswerIPsAreScopedToTheSelectedSideAndICEGeneration() async throws {
        let page = try XCTUnwrap(Bundle.main.url(forResource: "transport", withExtension: "html"))
        let html = try String(contentsOf: page, encoding: .utf8)
        let result = try await WKWebView().callAsyncJavaScript(#"""
            const script = new DOMParser().parseFromString(html, "text/html").querySelector("script").textContent;
            function sdp(username, candidates) {
                return ["v=0", "m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "a=fingerprint:sha-256 AA",
                        "a=ice-ufrag:" + username, ...candidates.map(c => "a=candidate:" + c)].join("\r\n");
            }
            const offer = sdp("offer", ["f 1 udp 100 192.0.2.10 56555 typ host",
                "g 1 udp 80 203.0.113.8 43210 typ srflx raddr 192.0.2.225 rport 56555",
                "h 1 udp 70 ff02::1 5022 typ host", "i 1 udp 60 224.0.0.1 5023 typ host",
                "j 1 udp 50 192.0.2.96 5010 typ host ufrag retired", "k 1 udp 40 other.local 5011 typ host",
                "m 1 udp 65 12345678-1234-4234-8234-123456789abc.local 5301 typ host"]);
            const answer = sdp("answer", ["f 1 udp 100 2001:db8::6 56555 typ host",
                "b 1 udp 90 second.local 5020 typ host", "b 1 udp 90 192.0.2.22 5020 typ host"]);
            const local = {id:"l", type:"local-candidate", protocol:"udp", candidateType:"host", port:56555, priority:100, foundation:"f"};
            const remote = {...local, id:"r", type:"remote-candidate", address:"peer.local"};
            const pair = {id:"pair", type:"candidate-pair", state:"succeeded", nominated:true, localCandidateId:"l", remoteCandidateId:"r"};
            const report = new Map([local, remote, pair].map(item => [item.id, item]));
            let pc;
            class Peer extends EventTarget {
                constructor() { super(); pc = this; this.iceGatheringState = "complete"; }
                getStats() { return report; }
                createDataChannel() { return {readyState:"connecting", close() {}}; }
                createOffer() { return {type:"offer", sdp:offer}; }
                createAnswer() { return {type:"answer", sdp:answer}; }
                setLocalDescription(value) {
                    this.localDescription = this.currentLocalDescription = value;
                    this.signalingState = value.type === "offer" ? "have-local-offer" : "stable";
                }
                setRemoteDescription(value) { this.currentRemoteDescription = value; this.signalingState = "stable"; }
                close() {}
            }
            const target = {webkit:{messageHandlers:{peerEvents:{postMessage() {}}}}};
            new Function("window", "RTCPeerConnection", script)(target, Peer);
            const api = target.jika, samples = [];
            async function sample(token) {
                const stats = JSON.parse(await api.connectionStatistics(token));
                samples.push([stats.localCandidate, stats.remoteCandidate].map(c => [c.address || "", ...(c.signaledAddresses || [])].join("|")));
            }
            await api.createOffer(1, {}); await api.acceptAnswer(1, {sdp:answer});
            await sample(1);
            remote.port = 5020; remote.priority = 90; remote.foundation = "b";
            delete local.priority; delete local.foundation;
            await sample(1); // Ambiguous remote addresses; local has only port and type.
            local.candidateType = "prflx"; local.port = 43210; local.priority = 80; local.foundation = "g";
            remote.usernameFragment = "retired";
            await sample(1); // Public IP is not the selected prflx endpoint, wrong-generation peer is ignored.
            pc.currentLocalDescription = {sdp:offer.replace("ice-ufrag:offer", "ice-ufrag:restart")};
            await sample(1);
            Object.assign(local, {candidateType:"host", port:56555, priority:100, foundation:"f"});
            Object.assign(remote, {port:56555, priority:100, foundation:"f"}); delete remote.usernameFragment;
            await api.createAnswer(2, {sdp:offer}); await sample(2); // Reverse the roles.
            report.set("other", {...local, id:"other"});
            await sample(2); // A second plausible stats record also prevents promotion.
            report.delete("other");
            Object.assign(remote, {port:5301, priority:65, foundation:"m", address:null});
            await sample(2); // Hidden stats address can be tied to a specific ICE mDNS record.
            remote.priority++;
            await sample(2); // Similar candidate on the same port does not establish identity.
            Object.assign(remote, {port:5011, priority:40, foundation:"k"});
            await sample(2); // Ordinary .local names are never used as native resolution requests.
            const late = "12345678-1234-4234-8234-123456789bbb.local";
            Object.assign(local, {port:7777, priority:77, foundation:"late"});
            const candidate = "candidate:late 1 udp 77 " + late + " 7777 typ host";
            pc.onicecandidate({candidate:{candidate, usernameFragment:"old"}});
            await sample(2); // Late events from a retired generation are ignored.
            pc.onicecandidate({candidate:{candidate, usernameFragment:"answer"}});
            await sample(2); // This socket was gathered after the one-off Answer.
            pc.currentLocalDescription = {sdp:answer.trimEnd() + "\r\na=" + candidate.replace("bbb.local", "ccc.local") + "\r\n"};
            await sample(2); // Conflicting candidate on same tuple is ambiguous.
            api.close(3);
            return samples;
            """#, arguments: ["html": html], in: nil, contentWorld: .page)
        let offerIPs = "|192.0.2.10|203.0.113.8"
        let answerIPs = "|2001:db8::6|192.0.2.22"
        XCTAssertEqual(result as? [[String]], [
            ["192.0.2.10", "2001:db8::6"], [offerIPs, "peer.local" + answerIPs],
            [offerIPs, "peer.local"], ["", "peer.local"], ["2001:db8::6", "192.0.2.10"],
            [answerIPs, "192.0.2.10"],
            ["2001:db8::6", "12345678-1234-4234-8234-123456789abc.local" + offerIPs],
            ["2001:db8::6", offerIPs], ["2001:db8::6", offerIPs],
            [answerIPs, offerIPs], ["12345678-1234-4234-8234-123456789bbb.local" + answerIPs, offerIPs],
            [answerIPs, offerIPs]
        ])
    }

    func testTrafficRatesRespectCounterScopeAndSession() throws {
        let session = UUID()
        func sample(sent: UInt64, received: UInt64, receiveScope: String, time: Double,
                    sessionID: UUID, since previous: ConnectionStatistics? = nil) throws -> ConnectionStatistics {
            try .sample(json: """
                {
                    "sent": { "id": "T1", "scope": "transport", "bytes": \(sent), "timestampMilliseconds": \(time) },
                    "received": { "id": "R1", "scope": "\(receiveScope)", "bytes": \(received), "timestampMilliseconds": \(time) }
                }
                """, sessionID: sessionID, since: previous)
        }
        let first = try sample(sent: 100, received: 200, receiveScope: "data-channel", time: 1000, sessionID: session)
        XCTAssertFalse(first.sentAsApplicationPayload)
        XCTAssertTrue(first.receivedAsApplicationPayload)
        XCTAssertNil(first.sendBitsPerSecond)
        XCTAssertNil(first.receiveBitsPerSecond)
        let second = try sample(sent: 300, received: 200, receiveScope: "data-channel", time: 1250, sessionID: session, since: first)
        XCTAssertEqual(second.sendBitsPerSecond, 6400)
        XCTAssertEqual(second.receiveBitsPerSecond, 0)
        let switched = try sample(sent: 650, received: 250, receiveScope: "transport", time: 1750, sessionID: session, since: second)
        XCTAssertFalse(switched.receivedAsApplicationPayload)
        XCTAssertEqual(switched.sendBitsPerSecond, 5600)
        XCTAssertEqual(switched.bytesReceived, 250)
        XCTAssertNil(switched.receiveBitsPerSecond)
        let cached = try sample(sent: 650, received: 250, receiveScope: "transport", time: 1750, sessionID: session, since: switched)
        XCTAssertNil(cached.sendBitsPerSecond)
        XCTAssertNil(cached.receiveBitsPerSecond)
        let reset = try sample(sent: 50, received: 280, receiveScope: "transport", time: 2000, sessionID: session, since: cached)
        XCTAssertNil(reset.sendBitsPerSecond)
        XCTAssertEqual(reset.receiveBitsPerSecond, 960)
        let newSession = try sample(sent: 1000, received: 1000, receiveScope: "transport", time: 3000, sessionID: UUID(), since: reset)
        XCTAssertNil(newSession.sendBitsPerSecond)
        XCTAssertNil(newSession.receiveBitsPerSecond)
        let unavailable = try ConnectionStatistics.sample(json: "{}", sessionID: session, since: reset)
        XCTAssertNil(unavailable.bytesSent)
        XCTAssertNil(unavailable.sendBitsPerSecond)
        XCTAssertNil(unavailable.localCandidate)
    }

    @MainActor
    func testDirectDataChannelBothWays() async throws {
        let previousLogID = DebugLogStore.shared.entries.last?.id ?? 0
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        let phone = Transport()
        let mac = Transport()
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = try XCTUnwrap(window.contentView)
        window.orderFront(nil)
        defer { window.close() }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        let container = try XCTUnwrap(window.rootViewController?.view)
        defer { window.isHidden = true }
        #endif
        for transport in [phone, mac] {
            transport.webView.frame = CGRect(x: 0, y: 0, width: 96, height: 80)
            container.addSubview(transport.webView)
        }
        let both = expectation(description: "Direct UDP connection verified by each peer")
        both.expectedFulfillmentCount = 2
        // WebKit also reports .connected when ICE switches an established peer's route.
        var phoneConnected = false
        var macConnected = false
        let receivedByMac = expectation(description: "Mac receives the phone message")
        let receivedByPhone = expectation(description: "Phone receives the reply")
        let terminalReady = expectation(description: "Separate terminal channel ready at both ends")
        terminalReady.expectedFulfillmentCount = 2
        let request = TerminalFrame.openTab(id: UUID(), tabID: UUID(), columns: 63, rows: 18)
        let receivedRequest = expectation(description: "Mac receives typed terminal request")
        let receivedOutput = expectation(description: "Phone receives binary PTY output")
        let reply = TerminalFrame.output(id: UUID(), bytes: Data([0, 0x1b, 0xff, 0xe3]))
        phone.onEvent = { event in
            switch event {
            case .connected where !phoneConnected:
                phoneConnected = true
                both.fulfill()
            case .failed(let reason): XCTFail(reason)
            case .message(let value) where value == "Reply 👋": receivedByPhone.fulfill()
            case .terminalReady: terminalReady.fulfill()
            case .terminal(let frame) where frame == reply: receivedOutput.fulfill()
            default: break
            }
        }
        mac.onEvent = { event in
            switch event {
            case .connected where !macConnected:
                macConnected = true
                both.fulfill()
            case .failed(let reason): XCTFail(reason)
            case .message(let value) where value == "Olá": receivedByMac.fulfill()
            case .terminalReady: terminalReady.fulfill()
            case .terminal(let frame) where frame == request: receivedRequest.fulfill()
            default: break
            }
        }
        do {
            let offer = try await phone.createOffer(stunURL: stun.url)
            // An older JIKA hands the authenticated description straight to WebRTC.
            let answer = try await mac.createAnswer(sdp: JIKAProtocolSDP.offer(offer, supported: [1]), stunURL: stun.url)
            try await phone.acceptAnswer(sdp: JIKAProtocolSDP.answer(answer, selected: 1))
            await fulfillment(of: [both, terminalReady], timeout: 20)
            let connectionLog = DebugLogStore.shared.entries.filter { $0.id > previousLogID }.map(\.line)
            for event in ["ice.offer.local", "ice.offer.remote", "ice.answer.local", "ice.answer.remote"] {
                XCTAssertTrue(connectionLog.contains { $0.contains(" \(event) ") && $0.contains(" connection=") &&
                    $0.contains("\n  a=candidate:") && $0.contains("\n  a=ice-pwd:") }, "Missing full SDP for \(event)")
            }
            XCTAssertTrue(connectionLog.contains { $0.contains(" ice.selected ") && $0.contains("\"selectedPair\"") &&
                $0.contains("\"stats\"") })
            let stats = try await phone.connectionStatistics()
            XCTAssertEqual(stats.localCandidate?.protocolName?.lowercased(), "udp")
            XCTAssertEqual(stats.remoteCandidate?.protocolName?.lowercased(), "udp")
            XCTAssertNotNil(stats.localCandidate?.candidateType)
            XCTAssertNotNil(stats.remoteCandidate?.candidateType)
            XCTAssertNil(stats.sendBitsPerSecond)
            XCTAssertTrue(stats.hasDirectUDPCandidatePair)
            // Reproduce WebKit's redacted host/prflx report at the native bridge. The two
            // consenting peers still exchange real interface reports over the live data channel.
            for peer in [phone, mac] {
                _ = try await peer.webView.evaluateJavaScript("""
                    window.originalStatistics = window.jika.connectionStatistics;
                    window.jika.connectionStatistics = async token => {
                        const report = JSON.parse(await window.originalStatistics(token));
                        report.localCandidate = {...report.localCandidate, candidateType: "host", address: "device.local"};
                        report.remoteCandidate = {...report.remoteCandidate, candidateType: "prflx", address: null};
                        delete report.peerSelectedLocalCandidate;
                        return JSON.stringify(report);
                    };
                    void 0;
                    """)
                peer.startDisplayNameExchange()
            }
            let interfaces = LANInterfaceAddresses.current()
            for peer in [phone, mac] {
                var details = try await peer.connectionStatistics()
                let deadline = ContinuousClock.now + .seconds(12)
                while details.remoteLANAddresses == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(150))
                    details = try await peer.connectionStatistics()
                }
                XCTAssertEqual(details.localInterfaceAddresses, interfaces.onDevice)
                let reported = try XCTUnwrap(details.remoteLANAddresses, "Expected a reply even when the peer has no LAN interfaces")
                XCTAssertEqual(reported, interfaces.shareableLAN)
                if !reported.isEmpty { XCTAssertEqual(details.remoteEndpointAddress, .interfaces(reported)) }
                _ = try await peer.webView.evaluateJavaScript("window.jika.connectionStatistics = window.originalStatistics; delete window.originalStatistics;")
            }
            func source(_ address: ConnectionStatistics.EndpointAddress) -> String {
                switch address {
                case .selected: return "selected(1)"
                case .peerSelectedLocal: return "peer-selected local(1)"
                case .peerObservedLocal: return "peer-observed(1)"
                case .routeSource: return "route estimate(1)"
                case .interfaces(let addresses): return "interfaces(\(addresses.count))"
                case .signaled(let addresses): return "signaled(\(addresses.count))"
                case .undisclosed: return "none(0)"
                }
            }
            for peer in [phone, mac] {
                let details = try await peer.connectionStatistics()
                let diagnostics = XCTAttachment(string: "local=\(source(details.localEndpointAddress)), remote=\(source(details.remoteEndpointAddress))")
                diagnostics.name = "Displayed IP sources on \(peer === phone ? "offerer" : "answerer")"
                diagnostics.lifetime = .keepAlways
                add(diagnostics)
            }
            let initialSent = try XCTUnwrap(stats.bytesSent)
            let initialReceived = try XCTUnwrap(stats.bytesReceived)
            try await phone.sendTerminal(request)
            try await mac.sendTerminal(reply)
            await fulfillment(of: [receivedRequest, receivedOutput], timeout: 5)
            try await exerciseScreenAudio(viewer: phone, host: mac)
            await phone.closeTerminalChannel()
            try await phone.send("Olá")
            await fulfillment(of: [receivedByMac], timeout: 5)
            try await mac.send("Reply 👋")
            await fulfillment(of: [receivedByPhone], timeout: 5)
            let deadline = ContinuousClock.now + .seconds(4)
            var updated = try await phone.connectionStatistics(since: stats)
            while ContinuousClock.now < deadline,
                  (updated.bytesSent ?? 0) <= initialSent || (updated.bytesReceived ?? 0) <= initialReceived {
                try await Task.sleep(for: .milliseconds(100))
                updated = try await phone.connectionStatistics(since: stats)
            }
            XCTAssertGreaterThan(try XCTUnwrap(updated.bytesSent), initialSent)
            XCTAssertGreaterThan(try XCTUnwrap(updated.bytesReceived), initialReceived)
            let unavailable = [
                ("local address", updated.localCandidate?.address == nil),
                ("remote address", updated.remoteCandidate?.address == nil),
                ("local port", updated.localCandidate?.port == nil),
                ("remote port", updated.remoteCandidate?.port == nil),
                ("RTT", updated.roundTripTimeSeconds == nil),
                ("available outgoing bitrate", updated.availableOutgoingBitsPerSecond == nil),
                ("transport bytes sent", updated.sentAsApplicationPayload),
                ("transport bytes received", updated.receivedAsApplicationPayload),
                ("DTLS version", updated.tlsVersion == nil), ("DTLS cipher", updated.dtlsCipher == nil),
                ("local certificate fingerprint", updated.localFingerprint == nil),
                ("remote certificate fingerprint", updated.remoteFingerprint == nil)
            ].filter { $0.1 }.map { $0.0 }
            if !unavailable.isEmpty { print("WebKit loopback fields unavailable: " + unavailable.joined(separator: ", ")) }
        } catch {
            phone.onEvent = nil
            mac.onEvent = nil
            await phone.close()
            await mac.close()
            throw error
        }
        // Closing one end may cause a WebKit SCTP abort event at the other end.
        // The round-trip assertions above concern the live session.
        phone.onEvent = nil
        mac.onEvent = nil
        await phone.close()
        await mac.close()
    }

    @MainActor
    private func exerciseScreenAudio(viewer: Transport, host: Transport) async throws {
        let id = UUID(), grant = UUID()
        let permission = expectation(description: "Viewer receives the screen grant")
        let subscription = expectation(description: "Host receives the matching screen subscription")
        let start = expectation(description: "Host receives the audio opt-in")
        let packet = Data([0xfc, 0xff, 0xfe]) // Stereo Opus silence.
        let decoder = try ScreenSystemAudioDecoder()
        let received = expectation(description: "Viewer receives the host's audio frame")
        let stop = expectation(description: "Host stops audio after viewer opts out")
        viewer.registeredScreenID = id
        host.registeredScreenID = id
        defer {
            viewer.onRegisteredScreenGrant = nil
            host.onRegisteredScreenRequested = nil
            viewer.onScreenAudioPacket = nil
            host.onScreenAudioRequested = nil
            viewer.registeredScreenID = nil
            host.registeredScreenID = nil
        }
        viewer.onRegisteredScreenGrant = { if $0 == grant { permission.fulfill() } }
        host.onRegisteredScreenRequested = { screen, permission, _ in
            if screen == id, permission == grant { subscription.fulfill() }
        }
        host.onScreenAudioRequested = { enabled in
            if enabled { start.fulfill() } else { stop.fulfill() }
        }
        viewer.onScreenAudioPacket = { frame in
            XCTAssertEqual(frame.data, packet)
            XCTAssertEqual(frame.sequence, 3)
            do {
                let decoded = try decoder.decode(frame.data)
                XCTAssertGreaterThan(decoded?.frameLength ?? 0, 0)
            } catch {
                XCTFail("Screen audio decode failed: \(error)")
            }
            received.fulfill()
        }
        try await host.setRegisteredScreenGrant(grant)
        await fulfillment(of: [permission], timeout: 5)
        try await viewer.openRegisteredScreen(id, hosting: false, grant: grant)
        await fulfillment(of: [subscription], timeout: 5)
        try await host.openRegisteredScreen(id, hosting: true, grant: grant)
        XCTAssertFalse(host.screenAudioRequested)
        try await viewer.requestScreenAudio(true, screenID: id)
        await fulfillment(of: [start], timeout: 5)
        try await host.sendScreenAudioPacket(packet, advance: 3, screenID: id)
        await fulfillment(of: [received], timeout: 5)
        try await exerciseScreenMicrophone(viewer: viewer, host: host, screenID: id, downlink: packet)
        #if os(macOS)
        try await exerciseRegisteredMacMicrophone(viewer: viewer, host: host, screenID: id)
        #endif
        let continued = expectation(description: "Viewer still receives Mac audio after microphone stops")
        viewer.onScreenAudioPacket = { frame in
            XCTAssertEqual(frame.sequence, 5)
            XCTAssertEqual(frame.data, packet)
            continued.fulfill()
        }
        try await host.sendScreenAudioPacket(packet, screenID: id)
        await fulfillment(of: [continued], timeout: 5)
        try await viewer.requestScreenAudio(false, screenID: id)
        await fulfillment(of: [stop], timeout: 5)
        await viewer.closeRegisteredScreen(id)
    }

    @MainActor
    private func exerciseScreenMicrophone(viewer: Transport, host: Transport, screenID: UUID, downlink: Data) async throws {
        let request = expectation(description: "Host receives the microphone request")
        let accepted = expectation(description: "Viewer receives the host's acceptance")
        let received = expectation(description: "Host receives the synthetic microphone data")
        let listening = expectation(description: "Viewer receives Mac audio while sending its microphone")
        let ended = expectation(description: "Viewer stops sending when host revokes acceptance")
        let packet = Data(repeating: 0x55, count: 640)
        viewer.onScreenAudioPacket = { frame in
            XCTAssertEqual(frame.sequence, 4)
            XCTAssertEqual(frame.data, downlink)
            listening.fulfill()
        }
        var viewerAccepted = false
        host.onScreenMicrophoneRequest = { if $0 { request.fulfill() } }
        viewer.onScreenMicrophoneAccepted = {
            viewerAccepted = true
            accepted.fulfill()
        }
        host.onScreenMicrophonePacket = { frame in
            XCTAssertEqual(frame.sequence, UInt32.max)
            XCTAssertEqual(frame.data, packet)
            received.fulfill()
        }
        viewer.onScreenMicrophoneUnavailable = { ended.fulfill() }
        defer {
            host.onScreenMicrophoneRequest = nil
            host.onScreenMicrophonePacket = nil
            viewer.onScreenMicrophoneAccepted = nil
            viewer.onScreenMicrophoneUnavailable = nil
            viewer.onScreenAudioPacket = nil
        }

        try await viewer.requestScreenMicrophone(true, screenID: screenID)
        await fulfillment(of: [request], timeout: 5)
        XCTAssertFalse(viewerAccepted)
        let revision = host.screenMicrophoneRequestRevision
        try await host.acceptScreenMicrophone(true, screenID: screenID, revision: revision)
        await fulfillment(of: [accepted], timeout: 5)
        XCTAssertNil(viewer.screenMicrophoneFailureReason)
        try await viewer.sendScreenMicrophonePacket(packet, sequence: .max, screenID: screenID)
        try await host.sendScreenAudioPacket(downlink, screenID: screenID)
        await fulfillment(of: [received, listening], timeout: 5)
        try await host.acceptScreenMicrophone(false, screenID: screenID, revision: revision, reason: "device")
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(viewer.screenMicrophoneFailureReason, "device")

        let retry = expectation(description: "Host receives a new microphone request")
        let denied = expectation(description: "Viewer sees the reason before media opens")
        host.onScreenMicrophoneRequest = { if $0 { retry.fulfill() } }
        viewer.onScreenMicrophoneUnavailable = { denied.fulfill() }
        try await viewer.requestScreenMicrophone(true, screenID: screenID)
        await fulfillment(of: [retry], timeout: 5)
        XCTAssertNil(viewer.screenMicrophoneFailureReason)
        try await host.acceptScreenMicrophone(false, screenID: screenID, revision: revision, reason: "stopped")
        try await host.acceptScreenMicrophone(false, screenID: screenID, reason: "disabled")
        await fulfillment(of: [denied], timeout: 5)
        XCTAssertEqual(viewer.screenMicrophoneFailureReason, "disabled")
    }
}

// Only the Binding request / XOR-MAPPED-ADDRESS exchange required by ICE.
// The fixture uses the packet's actual source endpoint and never relays data.
final class LoopbackSTUN {
    let url: String
    private let source: DispatchSourceRead

    init(delayMS: Int = 0) throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var boundSize = size
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &boundSize) == 0
            }
        }
        guard bound else {
            Darwin.close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        url = "stun:127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "JIKATests.STUN"))
        source.setEventHandler {
            if delayMS > 0 { usleep(UInt32(min(1000, delayMS)) * 1000) }
            Self.answerRequest(fd)
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    func stop() { source.cancel() }

    private static func answerRequest(_ fd: Int32) {
        var request = [UInt8](repeating: 0, count: 2048)
        var remote = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.recvfrom(fd, &request, request.count, MSG_DONTWAIT, $0, &size)
            }
        }
        let cookie: [UInt8] = [0x21, 0x12, 0xa4, 0x42]
        guard count >= 20, request[0] == 0, request[1] == 1, request[4..<8].elementsEqual(cookie) else { return }
        var reply: [UInt8] = [1, 1, 0, 12]
        reply += request[4..<20]
        reply += [0, 0x20, 0, 8, 0, 1]
        withUnsafeBytes(of: remote.sin_port) { reply += zip($0, cookie).map { $0 ^ $1 } }
        withUnsafeBytes(of: remote.sin_addr.s_addr) { reply += zip($0, cookie).map { $0 ^ $1 } }
        withUnsafePointer(to: &remote) { address in
            address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.sendto(fd, reply, reply.count, 0, $0, size)
            }
        }
    }
}
