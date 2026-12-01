import XCTest
import WebKit

@MainActor
final class TransportRecoveryTests: XCTestCase {
    private final class PageReady: NSObject, WKNavigationDelegate {
        let loaded = XCTestExpectation(description: "WebKit loaded the test page")
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
    }
    // Run the bundled transport with a controllable peer and clock. Neither real interface
    // changes nor a suspended simulator provide a deterministic order for these callbacks.
    private func exercise(_ scenario: String) async throws {
        let page = try XCTUnwrap(Bundle.main.url(forResource: "transport", withExtension: "html"))
        let html = try String(contentsOf: page, encoding: .utf8)
        let webView = WKWebView()
        let pageReady = PageReady()
        webView.navigationDelegate = pageReady
        webView.loadHTMLString("<html><body></body></html>", baseURL: nil)
        await fulfillment(of: [pageReady.loaded], timeout: 10)
        defer { webView.navigationDelegate = nil }
        let harness = """
            const source = new DOMParser().parseFromString(html, "text/html").querySelector("script").textContent;
            const events = [], timers = new Map(), channels = new Map();
            const local = {id: "l", protocol: "udp", candidateType: "host"};
            const remote = {id: "r", protocol: "udp", candidateType: "host"};
            const pair = {id: "p", type: "candidate-pair", state: "succeeded", nominated: true,
                          localCandidateId: "l", remoteCandidateId: "r"};
            const direct = new Map([local, remote, pair].map(value => [value.id, value]));
            let report = direct, pc, now = 1000, nextTimer = 1, monitor, token = 0;
            const clock = class extends Date { static now() { return now; } };
            const later = (callback, delay) => {
                const id = nextTimer++;
                timers.set(id, { at: now + delay, callback });
                return id;
            };
            function advance(ms) {
                now += ms;
                for (const [id, timer] of timers) {
                    if (timer.at <= now) { timers.delete(id); timer.callback(); }
                }
            }
            const channel = label => {
                const item = {label, ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
                    bufferedAmount: 0, readyState: "connecting", sent: [],
                    send(data) { this.sent.push(data); }, close() { this.readyState = "closed"; this.onclose?.(); }};
                channels.set(label, item);
                return item;
            };
            const fakeWindow = {webkit: {messageHandlers: {peerEvents: {postMessage: e => events.push(e)}}}};
            const Peer = class {
                constructor() { pc = this; this.connectionState = "connected"; this.iceConnectionState = "connected"; }
                getStats() { return typeof report === "function" ? report() : report; }
                createDataChannel(label, options) {
                    const item = channel(label); item.protocol = options?.protocol || ""; return item;
                }
                createOffer() { return new Promise(() => {}); }
                setRemoteDescription() { return new Promise(() => {}); }
                close() { this.closed = true; }
            };
            new Function("window", "RTCPeerConnection", "Date", "setTimeout", "clearTimeout",
                         "setInterval", "clearInterval", "performance", source)(
                fakeWindow, Peer, clock, later, id => timers.delete(id),
                cb => { monitor = cb; return 99; }, () => { monitor = undefined; }, {now: () => now});
            const api = fakeWindow.jika;
            const frame = (kind, payload = {}) => JSON.stringify({[kind]: payload});
            const seen = name => events.filter(e => e.event === name);
            const check = (ok, message) => { if (!ok) throw Error(message); };
            async function settle() { await Promise.resolve(); await Promise.resolve(); }
            function state(value) { pc.connectionState = value; pc.onconnectionstatechange(); }
            async function start(mode = "registered", role = "offer", options = {}) {
                token++; events.length = 0; channels.clear(); report = direct;
                if (role === "offer") api.createOffer(token, {mode, ...options});
                else {
                    const sdp = ["m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "a=fingerprint:sha-256 test",
                                 "a=candidate:1 1 udp 1 192.0.2.1 1024 typ host"].join(String.fromCharCode(10));
                    api.createAnswer(token, {mode, sdp});
                    const labels = mode === "guestScreen" ? ["jika-guest-screen-v2", "jika-guest-control-v1"] : ["peerlink.text.v1"];
                    for (const label of [...labels, "peerlink.terminal.v1"]) pc.ondatachannel({channel: channel(label)});
                }
                for (const item of channels.values()) { item.readyState = "open"; item.onopen?.(); }
                await settle();
                check(seen("connected").length === 1, "initial route");
            }
            """
        _ = try await webView.callAsyncJavaScript(harness + "\n" + scenario,
                                                  arguments: ["html": html], in: nil, contentWorld: .page)
    }

    func testLocalOfferUsesTheFirstVerifiedInterfaceBeforeGatheringCompletes() async throws {
        try await exercise("""
            const listeners = new Map();
            Peer.prototype.addEventListener = (name, cb) => listeners.set(name, cb);
            Peer.prototype.removeEventListener = name => listeners.delete(name);
            const wrong = "a=candidate:1 1 udp 100 10.9.0.2 45100 typ host";
            const right = "a=candidate:2 1 udp 101 172.20.10.1 45101 typ host";
            const header = ["m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "a=fingerprint:sha-256 test",
                            "a=ice-ufrag:test"].join(String.fromCharCode(13, 10)) + String.fromCharCode(13, 10);
            Peer.prototype.createOffer = () => ({type:"offer", sdp:header + wrong});
            Peer.prototype.setLocalDescription = function(desc) { this.localDescription = desc; this.iceGatheringState = "gathering"; };
            let checks = 0, ended = false;
            fakeWindow.webkit.messageHandlers.scopedICE = {postMessage: ({sdp}) => {
                checks++;
                return sdp.includes(right) ? header + right : "";
            }};
            const offer = api.createOffer(++token, {hotspotPeer:"172.20.10.2"}).then(result => { ended = true; return result; });
            await settle(); await settle();
            check(checks === 1 && !ended, "sent a host from the wrong interface");
            advance(1000);
            listeners.get("icecandidate")({candidate:{candidate:right.slice(2), usernameFragment:"stale"}});
            await settle();
            check(!ended, "used a candidate from a different ICE generation");
            listeners.get("icecandidate")({candidate:{candidate:right.slice(2), usernameFragment:"test"}});
            await settle(); await settle();
            check(ended && pc.iceGatheringState === "gathering", "waited for unrelated interfaces or the 8-second deadline");
            check((await offer).includes(right) && !(await offer).includes(wrong), "sent unverified candidates");
            """)
    }

    func testTemporaryDisconnectNeedsFreshVerifiedRoute() async throws {
        try await exercise("""
            await start();
            const term = channels.get("peerlink.terminal.v1");
            let oldResult;
            report = () => new Promise(resolve => { oldResult = resolve; });
            const oldCheck = monitor();
            state("disconnected"); state("connected");
            oldResult(direct); await oldCheck;
            check(seen("connected").length === 1, "stale snapshot resumed a newer path");
            await api.sendTerminal(token, {text: frame("input", {id: "old", bytes: "AQ=="})});
            const consumed = frame("outputConsumed", {id: "old", bytes: 1024});
            await api.sendTerminal(token, {text: consumed});
            await api.sendTerminal(token, {text: frame("close", {id: "old"})});
            await api.sendTerminal(token, {text: frame("requestPermission")});
            const interruptedCreation = await api.sendTerminal(token, {text: frame("createTab", {requestID: "old"})});
            check(interruptedCreation === "creationInterrupted", "viewer was not told the create request was dropped");
            const shellOutput = frame("output", {id: "new", bytes: "AQ=="});
            term.onmessage({data: shellOutput});
            check(!term.sent.length && !seen("terminal").length, "used unverified terminal path");
            report = new Map(); await monitor();
            report = () => Promise.reject(Error("statistics temporarily unavailable")); await monitor();
            advance(29000); state("disconnected");
            report = direct; await monitor();
            check(!pc.closed && seen("connected").length === 1, "disconnected state with stale stats");
            state("connected"); await settle();
            check(seen("connected").length === 2 && seen("terminalReady").length === 1, "failed to resume original terminal");
            check(seen("terminal").map(e => e.value).join() === shellOutput, "lost ordered output");
            const newKey = frame("input", {id: "new", bytes: "AQ=="});
            await api.sendTerminal(token, {text: newKey});
            const newTab = frame("createTab", {requestID: "new"});
            await api.sendTerminal(token, {text: newTab});
            advance(31000);
            check(!pc.closed && term.sent.join() === [consumed, frame("close", {id: "old"}), frame("requestPermission"), newKey, newTab].join(),
                  "lost a lifecycle frame, failed to send after recovery, or replayed stale input");
            return true;
            """)
    }

    func testTerminalSendsWithinBudgetAndRetriesTransientTransportPressure() async throws {
        try await exercise("""
            await start("registered", "answer");
            const term = channels.get("peerlink.terminal.v1");
            const output = bytes => frame("output", {id: "tab", bytes});
            const first = output("AQ=="), second = output("Ag=="), third = output("Aw==");
            const send = term.send.bind(term);
            let attempts = 0, hasPressure = true;
            term.send = data => {
                attempts++;
                if (hasPressure) throw new DOMException("Send buffer is full", "OperationError");
                send(data);
            };
            term.bufferedAmount = 128 * 1024 - first.length + 1;
            const pending = api.sendTerminal(token, {text: first});
            check(attempts === 0, "ignored the pending frame's size");
            term.bufferedAmount--;
            advance(20); await settle();
            check(attempts === 1 && !term.sent.length, "did not retry with room in the nominal budget");
            hasPressure = false;
            advance(20); await pending;
            check(term.sent.join() === first, "failed to send the first frame exactly once");

            report = new Map(); await monitor();
            await api.sendTerminal(token, {text: second});
            await api.sendTerminal(token, {text: third});
            hasPressure = true;
            report = direct; await monitor();
            check(term.readyState === "open" && term.sent.join() === first, "transient pressure closed the held queue");
            hasPressure = false;
            advance(20);
            check(term.sent.join() === [first, second, third].join(), "held output was dropped, reordered or repeated");

            hasPressure = true;
            const stalled = api.sendTerminal(token, {text: first});
            advance(5000);
            check(await stalled === "congested", "direct send ignored its congestion deadline");
            report = new Map(); await monitor();
            await api.sendTerminal(token, {text: second});
            report = direct; await monitor();
            advance(5000);
            check(term.readyState === "closed" && !pc.closed, "held congestion did not close only the terminal");
            return true;
            """)
    }

    func testScreenRateWireAcceptsEveryHalfStepAndRejectsNoncanonicalValues() async throws {
        try await exercise("""
            await start("guestScreen", "offer");
            const screen = channels.get("jika-guest-screen-v2");
            for (let step = 1; step <= 60; step++) {
                const wire = "high:" + step / 2;
                api.requestVideoQuality(token, {quality: wire});
                check(screen.sent.at(-1) === "jika-quality/" + wire, "lost rate " + wire);
            }
            api.requestVideoQuality(token, {quality: "medium"});
            check(screen.sent.at(-1) === "jika-quality/medium", "lost default rate");
            const bad = ["high:", "high:0", "high:30.5", "high:2.25", "high:2.0", "high:.5", "low:00.5",
                         "low:+1", "low:2e0", "medium:0.50", "medium: 0.5", "high:5:6", "other:3"];
            const sent = screen.sent.length;
            for (const wire of bad) {
                let rejected = false;
                try { api.requestVideoQuality(token, {quality: wire}); } catch { rejected = true; }
                check(rejected && screen.sent.length === sent, "accepted malformed rate " + wire);
            }
            await start("guestScreen", "answer");
            const host = channels.get("jika-guest-screen-v2");
            host.onmessage({data: "jika-quality/high:2.5"});
            check(seen("guestVideoQualityRequested").at(-1)?.value === "high:2.5", "host lost fractional rate");
            host.onmessage({data: "jika-quality/high:2.50"});
            check(host.readyState === "closed", "host accepted a malformed rate");
            return true;
            """)
    }

    func testGuestViewportIsOptionalAndKeepsOnlyTheLatestSizeThroughRecovery() async throws {
        try await exercise("""
            const label = "jika-viewer-viewport/guest";
            await start("guestScreen", "offer");
            const screen = channels.get("jika-guest-screen-v2");
            api.requestVideoViewport(token, {viewport: "768x1280"});
            check(!screen.sent.length && screen.readyState === "open", "viewport update touched a legacy peer's video channel");

            const wrong = channel(label + "/other");
            pc.ondatachannel({channel: wrong});
            check(wrong.readyState === "closed", "accepted viewport for an unrelated screen");
            const viewport = channel(label);
            pc.ondatachannel({channel: viewport});
            viewport.readyState = "open"; viewport.onopen();
            check(viewport.sent.join() === "768x1280", "lost the view size before optional channel open");
            api.requestVideoViewport(token, {viewport: "768x1280"});
            check(viewport.sent.length === 1, "reported the same viewport twice");
            report = new Map(); await monitor();
            api.requestVideoViewport(token, {viewport: "1280x768"});
            api.requestVideoViewport(token, {viewport: "1024x768"});
            check(viewport.sent.length === 1, "sent a viewport during route recovery");
            report = direct; await monitor();
            check(viewport.sent.join() === "768x1280,1024x768", "replayed a superseded viewport or lost the latest size");
            viewport.close();
            api.requestVideoViewport(token, {viewport: "1280x720"});
            check(screen.readyState === "open" && !pc.closed, "losing viewport negotiation ended video");

            await start("guestScreen", "answer");
            const host = channels.get(label);
            for (const data of ["0002x2", "8193x2", "2x1", "0x256", "1e2x2", "x1280", "768X1280", "768x1280" + String.fromCharCode(10)]) {
                host.onmessage({data});
            }
            check(!seen("guestVideoViewportRequested").length, "reported malformed dimensions");
            host.onmessage({data: "768x1280"});
            check(seen("guestVideoViewportRequested").at(-1)?.value === "768x1280", "host missed the first viewport");
            report = new Map(); await monitor();
            host.onmessage({data: "1280x768"});
            host.onmessage({data: "8192x2"});
            check(seen("guestVideoViewportRequested").length === 1, "published a viewport before route verification");
            report = direct; await monitor();
            check(seen("guestVideoViewportRequested").map(e => e.value).join() === "768x1280,8192x2",
                  "host failed to retain only the newest verified viewport");
            host.close();
            check(channels.get("jika-guest-screen-v2").readyState === "open" && !pc.closed,
                  "an old viewer declining the viewport channel closed the primary connection");
            return true;
            """)
    }

    func testRegisteredVideoViewportOnlyAppliesToTheAcceptedSubscription() async throws {
        try await exercise("""
            await start("registered", "answer");
            const grant = "11111111-1111-4111-8111-111111111111";
            const first = "22222222-2222-4222-8222-222222222222", second = "33333333-3333-4333-8333-333333333333";
            api.setRegisteredScreenGrant(token, {grant});
            const open = id => {
                const screen = channel("jika-screen/" + grant + "/" + id);
                pc.ondatachannel({channel: screen}); screen.readyState = "open"; screen.onopen();
                const viewport = channels.get("jika-viewer-viewport/" + id);
                viewport.readyState = "open"; viewport.onopen();
                return viewport;
            };
            const old = open(first);
            old.onmessage({data: "768x1280"});
            check(!seen("guestVideoViewportRequested").length, "applied viewport before host accepted the screen");
            api.acceptRegisteredScreen(token, {id: first, grant});
            check(seen("guestVideoViewportRequested").at(-1)?.screenID === first, "lost the accepted screen's viewport");
            api.closeRegisteredScreen(token, {id: first});
            check(old.readyState === "closed", "left viewport channel open after screen ended");
            const next = open(second);
            old.onmessage({data: "1280x768"});
            api.acceptRegisteredScreen(token, {id: second, grant});
            check(seen("guestVideoViewportRequested").length === 1, "applied stale size to a new screen");
            next.onmessage({data: "768x1280"});
            check(seen("guestVideoViewportRequested").map(e => e.screenID).join() === [first, second].join(),
                  "viewport notification lacked its screen scope");
            return true;
            """)
    }

    func testRegisteredTerminalRepairRequiresEstablishedChannelAndDiscardsOldInput() async throws {
        try await exercise("""
            await start();
            const label = "peerlink.terminal.v1";
            const original = channels.get(label);
            check(!api.reopenTerminalChannel(token), "replaced a working terminal");
            original.bufferedAmount = 1000000;
            const staleWrite = api.sendTerminal(token, {text:frame("input", {id:"old", bytes:"AQ=="})});
            report = new Map(); await monitor();
            original.close();
            check(seen("terminalClosed").length === 1 && !pc.closed, "terminal close ended the main session");
            check(api.reopenTerminalChannel(token) === "requested" && channels.get(label) === original,
                  "opened a new channel before route verification");
            report = direct; await monitor();
            const replacement = channels.get(label);
            check(replacement !== original && replacement.protocol === "jika-terminal-resume-v1", "no new terminal");
            replacement.readyState = "open"; replacement.onopen();
            original.onclose(); original.onopen();
            original.onmessage({data:frame("permission", {_0:true})});
            advance(25); await settle();
            check(await staleWrite === "discarded", "stale write crossed the channel boundary");
            check(!replacement.sent.length && !seen("terminal").length && seen("terminalClosed").length === 1 &&
                  seen("terminalReady").length === 2, "stale channel delivered input, a grant or closure");
            replacement.onmessage({data:frame("permission", {_0:false})});
            check(seen("terminal").length === 1, "fresh denial wasn't delivered");
            api.closeTerminalChannel(token);
            check(!api.reopenTerminalChannel(token), "reopened a terminal that was explicitly closed");

            await start("registered", "answer");
            const host = channels.get(label);
            host.close();
            const incoming = channel(label); incoming.protocol = "jika-terminal-resume-v1";
            pc.ondatachannel({channel:incoming});
            incoming.readyState = "open"; incoming.onopen();
            check(seen("terminalReady").length === 2, "paired host rejected a replacement channel");
            incoming.onmessage({data:new Uint8Array(1)});
            const rejected = channel(label); rejected.protocol = incoming.protocol;
            pc.ondatachannel({channel:rejected});
            check(rejected.readyState === "closed", "accepted a replacement after a protocol failure");

            await start("guestScreen", "offer");
            channels.get(label).close();
            check(!api.reopenTerminalChannel(token), "reopened a guest channel");
            await start();
            channels.get(label).onerror({error:{errorDetail:"fingerprint-failure"}});
            check(!api.reopenTerminalChannel(token), "reopened after an authentication failure");
            return true;
            """)
    }

    func testMissingStatsDeadlineAndTerminalFailures() async throws {
        try await exercise("""
            await start();
            report = () => { throw Error("no stats"); }; await monitor();
            advance(29000); report = new Map(); await monitor();
            advance(1000); await settle();
            check(!pc.closed, "first empty final snapshot ended the probing window early");
            advance(2000);
            check(pc.closed && seen("failed")[0]?.networkInterrupted, "repeated empty report extended grace");
            await start(); state("disconnected"); state("failed");
            check(pc.closed && seen("failed").length === 1, "failed connection entered grace");
            await start(); state("disconnected"); channels.get("peerlink.text.v1").close();
            check(pc.closed && seen("disconnected").length === 1, "actual DataChannel closure deferred");
            await start(); state("disconnected"); pc.iceConnectionState = "disconnected";
            channels.get("peerlink.text.v1").close();
            check(pc.closed && seen("failed")[0]?.networkInterrupted, "lost ICE path reported as an intentional close");
            await start(); pc.iceConnectionState = "failed"; pc.sctp = {transport: {state: "failed"}};
            channels.get("peerlink.text.v1").close();
            check(pc.closed && !seen("failed")[0]?.networkInterrupted, "retried a DTLS failure on close");
            await start(); state("disconnected"); channels.get("peerlink.text.v1").onerror({error: {}});
            check(pc.closed && seen("failed")[0]?.networkInterrupted, "actual DataChannel network error deferred");
            await start(); channels.get("peerlink.text.v1").onerror({error: {errorDetail: "fingerprint-failure"}});
            check(pc.closed && seen("failed")[0]?.networkInterrupted === false, "retried a fingerprint failure");
            await start(); pc.iceConnectionState = "failed"; state("failed");
            check(pc.closed && seen("failed")[0]?.networkInterrupted, "missed a confirmed ICE failure");
            await start(); state("disconnected"); state("connected"); await settle();
            report = new Map(); await monitor();
            remote.candidateType = "relay";
            report = new Map([["p", pair], ["r", remote]]); await monitor();
            check(pc.closed && seen("failed")[0]?.networkInterrupted === false, "known relay tolerated or retried");
            remote.candidateType = "host";
            await start(); report = new Map(); await monitor();
            channels.get("peerlink.text.v1").onmessage({data: "x".repeat(2049)});
            check(pc.closed && seen("failed").length === 1, "malformed data accepted while paused");
            return true;
            """)
    }

    func testDelayedRecoveryDeadlineSupersedesStaleStatsAndBoundsItsFinalProbe() async throws {
        try await exercise("""
            await start(); report = new Map(); await monitor();
            let releaseOld;
            report = () => new Promise(resolve => { releaseOld = resolve; });
            const old = monitor();
            report = direct;
            advance(45000); await settle();
            check(!pc.closed && seen("connected").length === 2, "overdue timer discarded a recovered direct route");
            releaseOld(new Map()); await old;
            advance(3000);
            check(!pc.closed && seen("failed").length === 0, "a stale snapshot undid recovery");

            for (const mode of ["registered", "guestScreen"]) {
                await start(mode); report = new Map(); await monitor();
                advance(45000); await settle();
                advance(1000); report = direct; await monitor();
                advance(2000);
                check(!pc.closed && seen("connected").length === 2, "first empty snapshot on resume ended " + mode);
            }

            await start(); report = new Map(); await monitor();
            let releaseFinal;
            report = () => new Promise(resolve => { releaseFinal = resolve; });
            advance(30000);
            advance(2000);
            check(pc.closed && seen("failed")[0]?.networkInterrupted, "hung getStats made the grace period unbounded");
            releaseFinal(direct); await settle();
            check(seen("connected").length === 1, "late success resurrected a closed peer");
            await start(); report = new Map(); await monitor();
            let prior;
            report = () => new Promise(resolve => { prior = resolve; });
            advance(30000); state("disconnected"); report = direct; state("connected");
            await settle(); prior(new Map()); await settle(); advance(2500);
            check(!pc.closed && seen("connected").length === 2, "connection-state change raced the final probe");
            return true;
            """)
    }

    func testCodecSelectionOnlyOnCapableHostAndScopedToTheScreen() async throws {
        try await exercise("""
            for (const protocol of ["", "jika-screen-codec-v1"]) {
                await start("guestScreen", "offer", {codec: "hevc"});
                const screen = channels.get("jika-guest-screen-v2");
                const activity = channel("jika-viewer-activity/guest");
                activity.protocol = protocol;
                pc.ondatachannel({channel: activity}); activity.readyState = "open"; activity.onopen();
                check(activity.sent.join() === (protocol ? "hevc" : ""), "sent wrong initial codec to host");
                api.setGuestVideoCodec(token, {codec: "h264"});
                check(activity.sent.join() === (protocol ? "hevc,h264" : ""), "wrong decoder fallback");
                check(!screen.sent.length && screen.protocol === "jika-quality/high", "broke legacy screen protocol");
            }
            await start("guestScreen", "answer");
            const hostActivity = channels.get("jika-viewer-activity/guest");
            check(hostActivity.protocol === "jika-screen-codec-v1", "new host did not advertise codecs");
            check(!seen("guestVideoCodecRequested").length, "selected HEVC for a legacy viewer");
            hostActivity.onmessage({data:"hevc"}); hostActivity.onmessage({data:"hevc"});
            hostActivity.onmessage({data:"h264"}); hostActivity.onmessage({data:"hevc"});
            check(seen("guestVideoCodecRequested").map(e => e.value).join() === "hevc,h264", "duplicated or retried a failed codec");

            await start("registered", "answer");
            const id = "11111111-1111-4111-8111-111111111111", grant = "22222222-2222-4222-8222-222222222222";
            api.setRegisteredScreenGrant(token, {grant});
            const registered = channel("jika-screen/" + grant + "/" + id);
            pc.ondatachannel({channel: registered}); registered.readyState = "open"; registered.onopen();
            const scoped = channels.get("jika-viewer-activity/" + id);
            scoped.onmessage({data:"hevc"});
            check(!seen("guestVideoCodecRequested").length, "used an unaccepted screen");
            api.acceptRegisteredScreen(token, {id, grant});
            check(seen("guestVideoCodecRequested")[0]?.screenID === id && seen("guestVideoCodecRequested")[0]?.value === "hevc",
                  "lost early registered codec");
            scoped.close();
            check(seen("guestVideoCodecRequested")[1]?.value === "h264" && registered.readyState === "open", "optional channel closure broke video");
            api.closeRegisteredScreen(token, {id}); scoped.onmessage({data:"hevc"});
            check(seen("guestVideoCodecRequested").length === 2, "delayed event from revoked screen");

            await start("registered", "offer");
            channels.get("peerlink.text.v1").onmessage({data:new TextEncoder().encode("screen-grant:" + grant).buffer});
            api.openRegisteredScreen(token, {id, grant, codec:"hevc"});
            const incoming = channel("jika-viewer-activity/" + id); incoming.protocol = "jika-screen-codec-v1";
            pc.ondatachannel({channel: incoming}); incoming.readyState = "open"; incoming.onopen();
            check(incoming.sent.join() === "hevc", "lost registered viewer's codec from screen creation");
            report = new Map(); await monitor();
            api.setGuestVideoCodec(token, {codec:"h264"});
            check(incoming.sent.join() === "hevc", "sent fallback before route verification");
            report = direct; await monitor();
            check(incoming.sent.join() === "hevc,h264", "lost registered fallback during route recovery");
            return true;
            """)
    }

    func testKeyframeRequestSurvivesBufferPressureAndHostThrottleOnIdleScreen() async throws {
        try await exercise("""
            await start("guestScreen", "offer");
            const viewer = channels.get("jika-guest-screen-v2");
            viewer.bufferedAmount = 32768;
            api.requestGuestVideoKeyframe(token); api.requestGuestVideoKeyframe(token);
            check(!viewer.sent.length, "sent requests into a full send buffer");
            viewer.bufferedAmount = viewer.bufferedAmountLowThreshold;
            viewer.onbufferedamountlow(); viewer.onbufferedamountlow();
            check(viewer.sent.join() === "keyframe", "lost or duplicated pending request on a still screen");
            await start("guestScreen", "answer");
            const host = channels.get("jika-guest-screen-v2");
            host.onmessage({data:"keyframe"});
            advance(100); host.onmessage({data:"keyframe"}); host.onmessage({data:"keyframe"});
            check(seen("guestVideoKeyframeRequested").length === 1, "did not limit incoming requests");
            advance(150);
            check(seen("guestVideoKeyframeRequested").length === 2, "silently dropped last request within throttle window");
            report = new Map(); await monitor();
            host.onmessage({data:"keyframe"}); advance(300);
            check(seen("guestVideoKeyframeRequested").length === 2, "served unverified route");
            report = direct; await monitor();
            check(seen("guestVideoKeyframeRequested").length === 3, "lost request as host route recovered");
            return true;
            """)
    }

    func testViewerBackgroundPausesOnlyTheCurrentGuestScreen() async throws {
        try await exercise("""
            await start("guestScreen", "offer");
            const screen = channels.get("jika-guest-screen-v2");
            const activity = channel("jika-viewer-activity/guest");
            pc.ondatachannel({channel: activity}); activity.readyState = "open"; activity.onopen();
            api.setGuestVideoViewerPaused(token, {paused: "1"});
            api.requestGuestVideoKeyframe(token);
            check(activity.sent.join() === "paused" && !screen.sent.length, "pause wasn't scoped to viewer activity");
            const bytes = (id, key) => {
                const chunk = new Uint8Array(15);
                const header = new DataView(chunk.buffer);
                header.setUint32(0, id); header.setUint32(4, 4); header.setUint8(10, key);
                return chunk.buffer;
            };
            screen.onmessage({data: bytes(1, 1)});
            report = new Map(); await monitor();
            api.setGuestVideoViewerPaused(token, {paused: "0"});
            api.setGuestVideoViewerPaused(token, {paused: "1"});
            report = direct; await monitor();
            check(!screen.sent.length && !seen("guestVideoPacket").length && activity.sent.join() === "paused", "early keyframe or stale resume");
            api.setGuestVideoViewerPaused(token, {paused: "0"}); api.requestGuestVideoKeyframe(token);
            screen.onmessage({data: bytes(2, 0)}); screen.onmessage({data: bytes(3, 1)});
            check(seen("guestVideoPacket").length === 1 && activity.sent.at(-1) === "viewing" && screen.sent.at(-1) === "keyframe",
                  "viewer failed to restart at a keyframe");
            await start("guestScreen", "answer");
            const aux = channels.get("jika-viewer-activity/guest");
            const send = keyFrame => api.sendGuestVideoPacket(token, {packet:"AQIDBA==", keyFrame});
            aux.onmessage({data:"paused"});
            check(send("1") === "waitingForKeyframe" && seen("guestVideoViewerPaused")[0]?.value === "1", "host continued sending");
            report = new Map(); await monitor();
            aux.onmessage({data:"viewing"});
            check(seen("guestVideoViewerPaused").length === 1, "host resumed before route verification");
            report = direct; await monitor();
            check(seen("guestVideoViewerPaused")[1]?.value === "0" && !seen("guestControlGrant").length &&
                  send("0") === "waitingForKeyframe" && send("1") === "delivered", "host resumed incorrectly");
            return true;
            """)
    }

    func testGuestRecoveryDoesNotReplayInputAndRequestsKeyframe() async throws {
        try await exercise("""
            const grant = "11111111-1111-4111-8111-111111111111";
            const input = {type: "input", grant, input: "click", sequence: 1};
            await start("guestScreen", "answer");
            const hostControl = channels.get("jika-guest-control-v1"), hostTerminal = channels.get("peerlink.terminal.v1");
            api.setGuestControlGrant(token, {grant});
            report = new Map(); await monitor();
            hostControl.onmessage({data: JSON.stringify(input)});
            hostTerminal.onmessage({data: frame("input", {id: "old", bytes: "AQ=="})});
            hostTerminal.onmessage({data: frame("openTab", {id: "old"})});
            const resize = frame("resize", {id: "old", columns: 40, rows: 10});
            hostTerminal.onmessage({data: resize});
            const consumed = frame("outputConsumed", {id: "old", bytes: 1024});
            hostTerminal.onmessage({data: consumed});
            const shellOutput = frame("output", {id: "still-allowed", bytes: "AQ=="});
            const ended = frame("ended", {id: "old", reason: "closed"});
            await api.sendTerminal(token, {text: frame("output", {id: "old", bytes: "AQ=="})});
            await api.sendTerminal(token, {text: ended});
            await api.sendTerminal(token, {text: shellOutput});
            check(api.sendGuestVideoPacket(token, {packet: "AQIDBA==", keyFrame: "1"}) === "congested", "sender terminated during grace");
            check(!hostTerminal.sent.length, "host output used unverified path");
            report = direct; await monitor();
            hostControl.onmessage({data: JSON.stringify(input)});
            hostControl.onmessage({data: JSON.stringify({...input, sequence: 2})});
            check(seen("guestInput").length === 1 && seen("terminal").map(e => e.value).join() === [resize, consumed].join(),
                  "unsafe terminal control or lost lifecycle frame");
            const cancel = {type: "cancel", grant, sequence: 3};
            hostControl.onmessage({data: JSON.stringify({...cancel, grant: "22222222-2222-4222-8222-222222222222"})});
            check(seen("guestInputInterrupted").length === 1, "accepted another grant's cancellation");
            hostControl.onmessage({data: JSON.stringify(cancel)});
            hostControl.onmessage({data: JSON.stringify(cancel)});
            check(seen("guestInputInterrupted").length === 2, "missed or duplicated drag cancellation");
            check(hostTerminal.sent.join() === [ended, shellOutput].join(), "host output lost or expired attachment leaked");
            await start("guestScreen");
            const screen = channels.get("jika-guest-screen-v2"), control = channels.get("jika-guest-control-v1");
            control.onmessage({data: JSON.stringify({type: "grant", grant})});
            report = new Map(); await monitor();
            const viewerTerminal = channels.get("peerlink.terminal.v1");
            const revoke = frame("permission", {_0: false, allowsInput: false});
            viewerTerminal.onmessage({data: shellOutput});
            viewerTerminal.onmessage({data: revoke});
            screen.onmessage({data: "reset"});
            check(seen("guestVideoReset").length === 1, "retained withdrawn screen image during recovery");
            api.requestGuestVideoKeyframe(token);
            api.sendGuestInput(token, {grant, input: "old click"});
            report = direct; await monitor();
            api.sendGuestInput(token, {grant, input: "new click"});
            const outgoing = control.sent.map(p => JSON.parse(p));
            check(seen("terminal").map(e => e.value).join() === revoke, "viewer replayed withdrawn output");
            check(screen.sent.join() === "keyframe" && outgoing.length === 2 && outgoing[0].type === "cancel" &&
                  outgoing[0].grant === grant && outgoing[0].sequence === 1 && outgoing[1].input === "new click" &&
                  outgoing[1].sequence === 2, "missing recovery frame/cancel or stale local control input");
            return true;
            """)
    }

    func testSustainedHighRefreshPointerIsPacedForLegacyHost() async throws {
        try await exercise("""
            await start("guestScreen");
            const grant = "11111111-1111-4111-8111-111111111111", input = frame("movePointer", {x: 0.25, y: 0.5});
            const viewerControl = channels.get("jika-guest-control-v1");
            viewerControl.onmessage({data: JSON.stringify({type: "grant", grant})});
            const stream = [];
            for (let i = 0; i < 360; i++) {
                advance(1000 / 120);
                const sent = api.sendGuestInput(token, {grant, input});
                stream.push(sent === "sent" ? viewerControl.sent.at(-1) : null);
                check(sent === "busy" || sent === "sent", "unexpected result on granted channel");
            }
            const transmitted = viewerControl.sent.length;
            check(transmitted >= 170 && transmitted <= 188 && viewerControl.readyState === "open", "viewer exceeded safe rate or starved");
            check(viewerControl.sent.every(p => !JSON.parse(p).requestAck), "required unnegotiated acknowledgements");
            await start("guestScreen", "answer");
            const host = channels.get("jika-guest-control-v1");
            api.setGuestControlGrant(token, {grant});
            for (const packet of stream) { advance(1000 / 120); if (packet) host.onmessage({data: packet}); }
            check(host.readyState === "open" && seen("guestInput").length === transmitted && host.sent.length === 1,
                  "paced pointer exhausted receiver budget or sent acknowledgements to old viewer");
            return true;
            """)
    }

    func testControlWindowBoundsDelayedDeliveryAndRevocationDiscardsQueuedInput() async throws {
        try await exercise("""
            await start("guestScreen");
            const grant = "11111111-1111-4111-8111-111111111111", next = "22222222-2222-4222-8222-222222222222";
            const input = frame("movePointer", {x: 0.25, y: 0.5}), control = channels.get("jika-guest-control-v1");
            const allow = value => control.onmessage({data: JSON.stringify({type: "grant", grant: value, inputAcks: true})});
            allow(grant);
            for (let i = 0; i < 120; i++) { advance(20); api.sendGuestInput(token, {grant, input}); }
            const stalled = [...control.sent];
            check(stalled.length === 24 && api.cancelGuestInput(token, {grant}) === "busy", "unbounded in-flight backlog");
            const ack = (value, sequence) => control.onmessage({data: JSON.stringify({type: "ack", grant: value, sequence})});
            ack(next, 24);
            check(api.sendGuestInput(token, {grant, input}) === "busy", "accepted acknowledgement for another grant");
            ack(grant, 24);
            control.bufferedAmount = 32768;
            check(api.cancelGuestInput(token, {grant}) === "busy" && control.readyState === "open", "congestion closed host grant");
            control.bufferedAmount = 0;
            check(api.cancelGuestInput(token, {grant}) === "sent" && api.sendGuestInput(token, {grant, input}) === "sent" &&
                  JSON.parse(control.sent[24]).type === "cancel" && JSON.parse(control.sent[25]).sequence === 26, "cancel lost ordering");
            allow("");
            check(api.sendGuestInput(token, {grant, input}) === "discarded" && api.cancelGuestInput(token, {grant}) === "discarded",
                  "replayed revoked grant");
            allow(next); api.closeGuestControlChannel(token, {grant});
            check(control.readyState === "open" && api.sendGuestInput(token, {grant: next, input}) === "sent",
                  "stale error closed new grant or reused old credit window");
            await start("guestScreen", "answer");
            const host = channels.get("jika-guest-control-v1"); api.setGuestControlGrant(token, {grant});
            check(JSON.parse(host.sent[0]).inputAcks === true, "host did not advertise flow control");
            for (const data of stalled) host.onmessage({data});
            const acks = host.sent.slice(1).map(JSON.parse);
            check(host.readyState === "open" && seen("guestInput").length === 24 &&
                  acks.map(p => p.sequence).join() === "8,16,24" && acks.every(p => p.type === "ack" && p.grant === grant),
                  "delayed SCTP delivery closed the channel or failed to return credit");
            return true;
            """)
    }

    func testSystemActionsUseHostMappingOnlyOnCompatibleControlGrants() async throws {
        try await exercise("""
            const grant = "11111111-1111-4111-8111-111111111111", next = "22222222-2222-4222-8222-222222222222";
            const input = frame("systemAction", {_0: "missionControl"});
            const legacyInput = frame("key", {_0: "upArrow", modifiers: ["control"]});
            await start("guestScreen", "answer");
            api.setGuestControlGrant(token, {grant});
            const offer = channels.get("jika-guest-control-v1").sent.map(JSON.parse).find(p => p.type === "grant");
            check(offer?.systemActions === true, "host did not advertise shortcut registration");
            await start("guestScreen");
            const control = channels.get("jika-guest-control-v1");
            control.onmessage({data: JSON.stringify(offer)});
            api.sendGuestInput(token, {grant, input, legacyInput});
            check(JSON.parse(control.sent.at(-1)).input === input, "sent a hard-coded shortcut to a capable host");
            control.onmessage({data: JSON.stringify({type: "grant", grant: next})});
            check(api.sendGuestInput(token, {grant, input, legacyInput}) === "discarded", "accepted a stale grant");
            api.sendGuestInput(token, {grant: next, input, legacyInput});
            check(JSON.parse(control.sent.at(-1)).input === legacyInput, "older host did not receive its compatible input");
            return true;
            """)
    }

    func testDirectTrackpadSupportIsBoundToTheGrantedHostAndResetsForLegacyHosts() async throws {
        try await exercise("""
            const grant = "11111111-1111-4111-8111-111111111111", next = "22222222-2222-4222-8222-222222222222";
            await start("guestScreen", "answer");
            const host = channels.get("jika-guest-control-v1");
            api.setGuestControlGrant(token, {grant});
            check(JSON.parse(host.sent.at(-1)).directTrackpad === false, "ordinary host advertised a trackpad");
            api.setGuestControlGrant(token, {grant: next, directTrackpad: "1"});
            const enabled = host.sent.at(-1);
            check(JSON.parse(enabled).directTrackpad === true, "capable host was not advertised");
            api.setGuestControlGrant(token, {grant: next, directTrackpad: "0"});
            const withdrawn = host.sent.at(-1);
            check(JSON.parse(withdrawn).directTrackpad === false, "host did not withdraw failed device");
            await start("guestScreen");
            const viewer = channels.get("jika-guest-control-v1");
            viewer.onmessage({data: enabled});
            check(seen("guestControlGrant").at(-1)?.directTrackpad === true, "viewer lost advertised capability");
            viewer.onmessage({data: withdrawn});
            check(seen("guestControlGrant").at(-1)?.value === next && seen("guestControlGrant").at(-1)?.directTrackpad === false,
                  "device failure did not preserve ordinary control");
            viewer.onmessage({data: JSON.stringify({type: "grant", grant: ""})});
            check(seen("guestControlGrant").at(-1)?.directTrackpad === false, "revoke retained direct capability");
            viewer.onmessage({data: JSON.stringify({type: "grant", grant})});
            check(seen("guestControlGrant").at(-1)?.directTrackpad === false, "older host inherited direct capability");
            return true;
            """)
    }

    func testRecoveryWithBufferedInputSendsCancellationBeforeNextGesture() async throws {
        try await exercise("""
            await start("guestScreen");
            const grant = "11111111-1111-4111-8111-111111111111", input = frame("moveDrag", {x: 0.3, y: 0.5});
            const control = channels.get("jika-guest-control-v1");
            control.onmessage({data: JSON.stringify({type: "grant", grant})});
            control.bufferedAmount = 32768;
            report = new Map(); await monitor(); report = direct; await monitor();
            check(!control.sent.length && api.sendGuestInput(token, {grant, input}) === "busy", "sent into saturated channel");
            control.bufferedAmount = 0;
            check(api.sendGuestInput(token, {grant, input}) === "sent", "healthy channel did not resume");
            check(control.sent.map(p => JSON.parse(p).type).join() === "cancel,input", "new input overtook recovery cancel");
            return true;
            """)
    }

    func testInvalidAndExcessiveControlPacketsStillCloseOnlyTheInputChannel() async throws {
        try await exercise("""
            for (const excessive of [false, true]) {
                await start("guestScreen", "answer");
                const grant = "11111111-1111-4111-8111-111111111111", input = frame("movePointer", {x: 0.1, y: 0.5});
                const control = channels.get("jika-guest-control-v1"); api.setGuestControlGrant(token, {grant});
                if (excessive) {
                    for (let i = 1; i <= 49; i++) control.onmessage({data: JSON.stringify({type: "input", grant, input, sequence: i})});
                } else { control.onmessage({data: "{}"}); }
                const reason = excessive ? "control.rate-limited" : "control.invalid-message";
                check(seen("guestDiagnostic").some(e => e.value.startsWith(reason + " ")) && control.readyState === "closed" &&
                      channels.get("jika-guest-screen-v2").readyState === "open", "invalid or excessive input failed open");
            }
            return true;
            """)
    }

    func testGuestDisplaySleepChangedDuringRouteRecoveryUsesTheLatestState() async throws {
        try await exercise("""
            await start("guestScreen", "answer");
            const screen = channels.get("jika-guest-screen-v2");
            report = new Map(); await monitor();
            api.setGuestDisplayAsleep(token, {asleep: "1"});
            api.setGuestDisplayAsleep(token, {asleep: "0"});
            api.setGuestDisplayAsleep(token, {asleep: "1"});
            check(screen.sent.length === 0, "display state sent before recovery");
            report = direct; await monitor();
            check(screen.sent.join() === "display-asleep-v1", "lost or replayed obsolete sleep states");
            check(api.sendGuestVideoPacket(token, {packet: "AQIDBA==", keyFrame: "1"}) === "waitingForKeyframe",
                  "a queued video frame was sent after the display went to sleep");
            api.setGuestDisplayAsleep(token, {asleep: "0"});
            check(screen.sent.at(-1) === "display-awake-v1", "viewer missed local wake");
            check(api.sendGuestVideoPacket(token, {packet: "AQIDBA==", keyFrame: "0"}) === "waitingForKeyframe",
                  "resumed with an interframe referencing the old image");
            return true;
            """)
    }

    func testViewerReceivesInitialSleepAfterConnectionWithoutVideoOrControlGrant() async throws {
        try await exercise("""
            api.createOffer(++token, {mode: "guestScreen"});
            const screen = channels.get("jika-guest-screen-v2");
            for (const item of channels.values()) { item.readyState = "open"; item.onopen?.(); }
            screen.onmessage({data: "screen-started-v1"});
            screen.onmessage({data: "display-asleep-v1"});
            screen.onmessage({data: "display-awake-v1"});
            screen.onmessage({data: "display-asleep-v1"});
            check(!seen("guestDisplayAsleep").length, "delivered state before the viewer was connected");
            await settle();
            const order = events.map(e => e.event);
            check(order.indexOf("connected") < order.indexOf("guestScreenAvailable") &&
                  order.indexOf("guestScreenAvailable") < order.indexOf("guestDisplayAsleep") &&
                  seen("guestDisplayAsleep").map(e => e.value).join() === "1", "missing latest initial display state");
            const chunk = (id, key) => {
                const data = new ArrayBuffer(15), header = new DataView(data);
                header.setUint32(0, id); header.setUint32(4, 4); header.setUint8(10, key);
                return data;
            };
            screen.onmessage({data: chunk(1, 1)});
            api.requestGuestVideoKeyframe(token);
            check(!seen("guestControlGrant").length && !seen("guestVideoPacket").length && !screen.sent.includes("keyframe"),
                  "initial display-off state required a grant or forwarded video");
            screen.onmessage({data: "display-awake-v1"});
            screen.onmessage({data: chunk(2, 0)});
            check(seen("guestDisplayAsleep").at(-1)?.value === "0" && !seen("guestVideoPacket").length,
                  "used an interframe from the old image");
            screen.onmessage({data: chunk(3, 1)});
            check(seen("guestVideoPacket").length === 1, "first awake keyframe missing");
            return true;
            """)
    }

    func testRegisteredDisplaySleepStatusIsScopedToTheOpenScreen() async throws {
        try await exercise("""
            await start("registered", "offer");
            const grant = "11111111-1111-4111-8111-111111111111";
            const screens = ["22222222-2222-4222-8222-222222222222", "33333333-3333-4333-8333-333333333333"];
            channels.get("peerlink.text.v1").onmessage({data: new TextEncoder().encode("screen-grant:" + grant).buffer});
            for (const id of screens) {
                api.openRegisteredScreen(token, {id, grant});
                const screen = channels.get("jika-screen/" + grant + "/" + id);
                screen.readyState = "open"; screen.onopen();
                screen.onmessage({data: "display-asleep-v1"});
                api.closeRegisteredScreen(token, {id});
                screen.onmessage({data: "display-awake-v1"});
            }
            check(seen("guestDisplayAsleep").map(e => e.screenID + "/" + e.value).join() ===
                  screens.map(id => id + "/1").join(), "opening a second screen lost or replayed sleep state");
            check(!seen("guestControlGrant").length && !seen("guestVideoPacket").length, "view-only display depended on input or video");
            return true;
            """)
    }

    func testGuestCursorPreferenceAndReadOnlyPositionsSurviveRecovery() async throws {
        try await exercise("""
            await start("guestScreen", "answer");
            const hostScreen = channels.get("jika-guest-screen-v2");
            const send = position => api.sendGuestCursorPosition(token, {position});
            hostScreen.onmessage({data: "cursor-mode/local"});
            check(seen("guestCursorModeRequested")[0]?.value === "local", "host did not receive preference");
            check(send("65535,0") !== "accepted", "unshared cursor sample was accepted");
            check(!hostScreen.sent.length, "sent a position before sharing");
            api.setGuestScreenAvailable(token, {available: "1"});
            check(send("65535,0") === "accepted", "authorized sample was not retained");
            send("65535,0"); send("65536,0"); send("-1,0");
            check(hostScreen.sent.join() === "screen-started-v1,cursor-position/65535,0", "read-only position or validation failed");
            hostScreen.bufferedAmount = 90000;
            check(send("42,100") === "accepted", "backpressured sample was not retained");
            send("33,400"); send("hidden");
            hostScreen.bufferedAmount = 0; hostScreen.onbufferedamountlow();
            check(hostScreen.sent.length === 3 && hostScreen.sent.at(-1) === "cursor-position/hidden", "replayed queued positions");
            api.setGuestDisplayAsleep(token, {asleep: "1"}); send("11,12");
            check(hostScreen.sent.at(-1) === "display-asleep-v1", "leaked a sleeping display cursor");
            api.setGuestDisplayAsleep(token, {asleep: "0"}); send("11,12");
            api.setGuestScreenAvailable(token, {available: "0"}); send("13,14");
            check(hostScreen.sent.at(-1) === "screen-stopped-v1", "leaked a stopped display cursor");

            await start("guestScreen", "offer");
            const viewer = channels.get("jika-guest-screen-v2");
            api.requestGuestCursorMode(token, {mode: "embedded"});
            check(!viewer.sent.length, "default preference added unsolicited traffic");
            api.requestGuestCursorMode(token, {mode: "local"});
            viewer.onmessage({data: "cursor-position/100,200"});
            check(!seen("guestCursorPosition").length, "delivered an unshared position");
            viewer.onmessage({data: "screen-started-v1"});
            viewer.onmessage({data: "cursor-position/65536,0"});
            viewer.onmessage({data: "cursor-position/100,200"});
            check(seen("guestCursorPosition").length === 1 && seen("guestCursorPosition")[0].value === "100,200", "invalid incoming coordinate");
            report = new Map(); await monitor();
            viewer.onmessage({data: "cursor-position/110,220"});
            report = direct; await monitor();
            check(viewer.sent.filter(item => item === "cursor-mode/local").length === 2, "viewer did not resync cursor mode");
            check(seen("guestCursorPosition").length === 1, "position forwarded on an unverified route");
            api.requestGuestCursorMode(token, {mode: "embedded"});
            viewer.onmessage({data: "cursor-position/40,55"});
            check(seen("guestCursorPosition").length === 1, "stale local position forwarded after changing mode");
            return true;
            """)
    }

    func testRegisteredCursorPendingUntilSubscriptionAcceptedAndClearedOnClose() async throws {
        try await exercise("""
            await start("registered", "answer");
            const id = "11111111-1111-4111-8111-111111111111", grant = "22222222-2222-4222-8222-222222222222";
            api.setRegisteredScreenGrant(token, {grant});
            const screen = channel("jika-screen/" + grant + "/" + id);
            pc.ondatachannel({channel: screen}); screen.readyState = "open"; screen.onopen();
            const activity = channels.get("jika-viewer-activity/" + id);
            activity.onmessage({data: "paused"});
            screen.onmessage({data: "cursor-mode/local"});
            api.sendGuestCursorPosition(token, {position: "2,3"});
            check(!screen.sent.length && !seen("guestCursorModeRequested").length && !seen("guestVideoViewerPaused").length,
                  "used unaccepted subscription");
            api.acceptRegisteredScreen(token, {id, grant});
            check(seen("guestCursorModeRequested")[0]?.screenID === id, "lost early registered preference");
            check(seen("guestVideoViewerPaused")[0]?.screenID === id, "lost scoped viewer pause");
            activity.onmessage({data: "viewing"});
            api.sendGuestCursorPosition(token, {position: "2,3"});
            check(screen.sent.at(-1) === "cursor-position/2,3", "missing scoped read-only position");
            api.closeRegisteredScreen(token, {id});
            activity.onmessage({data: "paused"});
            check(seen("guestVideoViewerPaused").length === 2, "old subscription paused a new screen");
            screen.onmessage({data: "cursor-mode/embedded"}); screen.onbufferedamountlow();
            check(seen("guestCursorModeRequested").length === 1 && screen.sent.length === 1, "closed channel published a cursor");
            return true;
            """)
    }

    func testRegisteredScreenReportsInputChannelLossWhileVideoRemainsOpen() async throws {
        try await exercise("""
            await start("registered", "answer");
            const id = "11111111-1111-4111-8111-111111111111", grant = "22222222-2222-4222-8222-222222222222";
            api.setRegisteredScreenGrant(token, {grant});
            const screen = channel("jika-screen/" + grant + "/" + id);
            pc.ondatachannel({channel: screen}); screen.readyState = "open"; screen.onopen();
            api.acceptRegisteredScreen(token, {id, grant});
            const control = channels.get("jika-screen-control/" + id);
            control.readyState = "open"; control.onopen();
            control.close();
            const diagnostics = seen("guestDiagnostic").map(e => e.value.split(" ")[0]);
            check(diagnostics.includes("control.open") && diagnostics.includes("control.close"),
                  "registered screen did not record the control channel lifecycle");
            check(screen.readyState === "open" && seen("guestControlAvailable").at(-1)?.value === "0",
                  "expected independent video and input channels");
            return true;
            """)
    }
}
