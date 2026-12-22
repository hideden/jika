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
                constructor(options) { pc = this; this.options = options; this.connectionState = "connected"; this.iceConnectionState = "connected"; }
                getStats() { return typeof report === "function" ? report() : report; }
                createDataChannel(label, options) {
                    const item = channel(label);
                    Object.assign(item, {protocol: ""}, options);
                    return item;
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

    private func exerciseTrickle(_ scenario: String) async throws {
        try await exercise("""
            const nl = String.fromCharCode(13, 10), added = [], listeners = new Map();
            const head = ["v=0", "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
                          "a=fingerprint:sha-256 test", "a=ice-ufrag:local", ""].join(nl);
            const marker = "a=x-jika-trickle:1" + nl;
            const answer = head.replace("local", "remote").replace("m=", marker + "m=");
            const host = "candidate:1 1 udp 100 192.0.2.2 45101 typ host";
            const external = "candidate:2 1 udp 99 198.51.100.1 45105 typ srflx";
            const candidates = "a=" + external + nl + "a=" + host + nl;
            Object.assign(Peer.prototype, {
                createOffer() { return {type:"offer", sdp:head}; },
                setLocalDescription(desc) {
                    this.localDescription = desc; this.iceGatheringState = "gathering";
                    this.signalingState = "have-local-offer";
                },
                setRemoteDescription(desc) { this.remoteDescription = desc; this.signalingState = "stable"; },
                addIceCandidate(candidate) { added.push(candidate); },
                addEventListener(name, cb) { listeners.set(name, cb); },
                removeEventListener(name) { listeners.delete(name); }
            });
            const reject = async (fn, reason) => {
                try { await fn(); } catch { return; }
                throw Error(reason);
            };
            const batch = (items, done = false, ufrag = "remote") =>
                api.addCandidates(token, {json:JSON.stringify({ufrag, candidates:items, done})});
            await api.createOffer(++token, {signalOffer:"1"});
            const offer = () => api.completeSignalOffer(token, {trickle:"1", preferred:"host"});
            """ + "\n" + scenario)
    }

    func testTURNOnlyFollowsFailedDirectICEAfterNegotiatedFullAnswer() async throws {
        try await exerciseTrickle("""
            const remoteSDP = head.replace("local", "remote") + candidates;
            Peer.prototype.setLocalDescription = function(desc) {
                this.localDescription = {type:"offer", sdp:head + candidates};
                this.iceGatheringState = "complete";
                this.signalingState = "have-local-offer";
                this.iceConnectionState = "checking";
                this.connectionState = "connecting";
            };
            async function attempt(enabled) {
                events.length = 0;
                await api.createOffer(++token, {});
                await api.acceptAnswer(token, {sdp:remoteSDP, turnFallback:enabled});
            }
            await attempt(false);
            advance(12001);
            check(!seen("failed").length, "legacy Answer triggered a TURN timeout");
            await attempt(true);
            advance(11999);
            check(!seen("failed").length, "cut short ordinary ICE or gateway mapping");
            advance(1);
            check(seen("failed")[0]?.initialICEFailed, "full direct deadline didn't permit a retry");
            await attempt(true);
            pc.iceConnectionState = "failed"; state("failed");
            check(seen("failed")[0]?.initialICEFailed, "initial ICE failure didn't trigger TURN");
            await attempt(true);
            pc.iceConnectionState = "failed"; pc.sctp = {transport:{state:"failed"}}; state("failed");
            check(!seen("failed")[0]?.initialICEFailed, "retry after DTLS failure");
            await attempt(true);
            channels.get("peerlink.text.v1").onerror({error:{errorDetail:"fingerprint-failure"}});
            check(!seen("failed")[0]?.initialICEFailed, "retry after fingerprint mismatch");
            await attempt(true);
            channels.get("peerlink.text.v1").onerror({error:{errorDetail:"sctp-failure"}});
            check(!seen("failed")[0]?.initialICEFailed, "retry without evidence of an ICE failure");
            await attempt(true);
            pc.iceConnectionState = "completed"; pc.oniceconnectionstatechange();
            pc.iceConnectionState = "failed"; state("failed");
            check(!seen("failed")[0]?.initialICEFailed, "retried after successful ICE");
            """)
    }

    func testDirectAnswerIsAppliedAndClosingCancelsTheFallbackDeadline() async throws {
        try await exerciseTrickle("""
            const sdp = head.replace("local", "remote") + candidates;
            Peer.prototype.setLocalDescription = function() {
                this.localDescription = {type:"offer", sdp:head + candidates};
                this.iceGatheringState = "complete";
                this.signalingState = "have-local-offer";
                this.iceConnectionState = "checking";
                this.connectionState = "connecting";
            };
            await api.createOffer(++token, {});
            await reject(() => api.acceptAnswer(token, {sdp:head, turnFallback:true}), "malformed Answer");
            await api.acceptAnswer(token, {sdp, turnFallback:true});
            check(pc.remoteDescription?.sdp === sdp, "direct Answer did not reach WebRTC");
            api.close(token);
            await api.createOffer(++token, {});
            await api.acceptAnswer(token, {sdp, turnFallback:true});
            pc.iceConnectionState = "connected";
            pc.oniceconnectionstatechange();
            advance(12001);
            check(!seen("failed").length, "old timer affected the next connection");
            """)
    }

    func testRelayCandidatesAreOptInAndNeverAcceptedForGuestOrPartialOffers() async throws {
        try await exerciseTrickle("""
            const server = {urls:["turn:example.org:3478"], username:"someone", credential:"private"};
            const relay = external.replace("srflx", "relay");
            const remoteSDP = head.replace("local", "remote") + "a=" + relay + nl;
            const turn = {turn:true, turnServer:server};
            for (const extra of [{signalOffer:"1"}, {hotspotPeer:"192.0.2.2"}, {trickle:"1"}, {reducedPath:"host"},
                                 {mode:"guestScreen"}, {mode:"keyExchange"}, {stunURL:"stun:server"}, {turn:false}]) {
                await reject(() => api.createOffer(++token, {...turn, ...extra}), "unexpected TURN opt-in");
            }
            await reject(() => api.createAnswer(++token, {sdp:remoteSDP}), "direct Answer accepted relay");
            await reject(() => api.createAnswer(++token, {turn:true, sdp:remoteSDP}), "host lacks credentials");
            let gathered = candidates;
            Peer.prototype.setLocalDescription = function(desc) {
                this.localDescription = {type:"offer", sdp:head + gathered};
                this.iceGatheringState = "complete";
                this.signalingState = "have-local-offer";
            };
            await reject(() => api.createOffer(++token, turn), "expected an actual TURN allocation");
            await api.createOffer(++token, {turn:true});
            await reject(() => api.acceptAnswer(token, {sdp:head + candidates}), "host didn't supply a relay");
            await api.acceptAnswer(token, {sdp:remoteSDP});
            gathered += "a=" + relay + nl;
            const offerSDP = await api.createOffer(++token, turn);
            check(offerSDP.includes("typ relay") && !offerSDP.includes(server.credential), "TURN offer");
            check(offerSDP.includes("typ host") && (pc.options.iceTransportPolicy ?? "all") === "all",
                  "TURN negotiation lost the direct candidates");
            await api.acceptAnswer(token, {sdp:remoteSDP});
            pc.onicecandidateerror({url:server.urls[0], errorText:server.credential});
            check(!seen("iceDiagnostic").some(item => item.token === token && item.detail), "TURN diagnostics leaked details");
            remote.candidateType = "relay";
            for (const item of channels.values()) { item.readyState = "open"; item.onopen?.(); }
            await settle();
            check(seen("connected").at(-1)?.value === "TURN · host ↔ relay", "wrong selected route");
            """)
    }

    func testTrickleStartsEmptyThenChecksCandidateOrderGenerationAndCompletion() async throws {
        try await exerciseTrickle("""
            const initial = await offer();
            check(initial.includes(marker) && !initial.includes("candidate:"), "no empty Offer");
            await reject(() => batch([host]), "accepted before Answer");
            for (const sdp of [head, answer + marker, head + marker, answer + "a=end-of-candidates" + nl,
                              answer.replace("m=", "a=x-jika-gateway-mapping:1" + nl + "m=")]) {
                await reject(() => api.acceptAnswer(token, {sdp}), "accepted invalid incremental Answer");
            }
            await api.acceptAnswer(token, {sdp:answer});
            check(!pc.remoteDescription.sdp.includes(marker), "passed private marker to WebKit");
            pc.localDescription.sdp += candidates;
            const delta = JSON.parse(await api.nextCandidates(token));
            check(!delta.done && delta.ufrag === "local" && delta.candidates.join() === [host, external].join(),
                  "failed to prioritize previous path after empty offer");
            pc.iceGatheringState = "complete";
            const last = JSON.parse(await api.nextCandidates(token));
            check(last.done && last.candidates.length === 0, "missing or repeated last delta");
            await reject(() => api.nextCandidates(token), "sent after end");
            await reject(() => batch([host], false, "old"), "accepted previous ICE generation");
            for (const invalid of [host, external.replace("udp", "tcp"), external.replace("srflx", "relay"),
                                   external + " ufrag stale", external + nl + "a=ice-pwd:x"]) {
                await reject(() => batch([host, invalid]), "accepted invalid candidate");
            }
            check(added.length === 0, "partially applied invalid batch");
            check(await batch([host]) === "more", "expected another batch");
            await reject(() => batch([host]), "applied duplicate candidate");
            check(await batch([external], true) === "done", "did not close exchange");
            check(added.map(c => c.candidate).join() === [host, external, ""].join() &&
                  added.every(c => c.sdpMLineIndex === 0 && c.usernameFragment === "remote"), "wrong remote generation");
            await reject(() => batch([], true), "reopened finished exchange");
            """)
    }

    func testTricklePrioritizesPreviousPairAndFinishesWhenDirectRouteWorks() async throws {
        try await exerciseTrickle("""
            pc.localDescription.sdp += candidates;
            const initial = await offer();
            check(initial.includes(host) && !initial.includes(external), "did not narrow initial Offer");
            await api.acceptAnswer(token, {sdp:answer});
            const next = JSON.parse(await api.nextCandidates(token));
            check(!next.done && next.candidates.join() === external, "lost alternate path");
            let last;
            const waiting = api.nextCandidates(token).then(value => { last = JSON.parse(value); });
            await settle();
            check(listeners.has("icecandidate") && !last, "not waiting for STUN");
            const text = channels.get("peerlink.text.v1");
            text.readyState = "open"; text.onopen();
            await settle(); await settle(); await settle();
            check(seen("connected").length === 1 && last?.done, "kept waiting after verified route");
            await waiting;
            check(last.candidates.length === 0 && listeners.size === 0, "stale candidate or listener");
            """)
    }

    func testLegacyAnswerStillRequiresCandidatesAfterTrickleDowngrade() async throws {
        try await exerciseTrickle("""
            await offer();
            pc.localDescription.sdp += candidates;
            pc.iceGatheringState = "complete";
            const full = await api.completeSignalOffer(token, {trickle:"0"});
            check(!full.includes(marker) && full.includes(host) && full.includes(external), "incomplete fallback");
            await reject(() => api.acceptAnswer(token, {sdp:head}), "accepted empty legacy Answer");
            await reject(() => api.acceptAnswer(token, {sdp:answer + candidates}), "accepted partial legacy Answer");
            await api.acceptAnswer(token, {sdp:head + candidates});
            await reject(() => batch([host]), "legacy session accepted deltas");
            """)
    }

    func testRecentExternalRouteSendsOnlyFreshSTUNCandidatesWithoutWaitingForOtherInterfaces() async throws {
        try await exerciseTrickle("""
            const config = {stunURL:"stun:127.0.0.1:3478", reducedPath:"srflx"};
            const candidate = "candidate:3 1 udp 150 198.51.100.7 45250 typ srflx";
            const result = "a=" + candidate + nl;
            let ready;
            const pending = api.createOffer(++token, config).then(sdp => { ready = sdp; });
            await settle(); await settle();
            pc.localDescription.sdp += "a=" + host + nl;
            listeners.get("icecandidate")();
            await settle();
            check(!ready, "assumed a host-only path");
            pc.localDescription.sdp += result;
            listeners.get("icecandidate")();
            await settle(); await settle(); await settle();
            check(ready && ready.includes(result) && !ready.includes(host) && !ready.includes(marker),
                  "did not use the first fresh srflx candidate");
            await pending;
            check(pc.iceGatheringState === "gathering" && listeners.size === 0, "waited for unrelated interfaces");
            await reject(() => api.createOffer(++token, {reducedPath:"srflx"}), "created stale external address");
            await reject(() => api.createOffer(++token, {reducedPath:"relay"}), "accepted relay");
            await reject(() => api.createOffer(++token, {...config, mode:"guestScreen"}), "narrowed guest offer");
            """)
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

    func testICEDiagnosticsIncludeBothDescriptionsAndSelectedPair() async throws {
        try await exercise("""
            const mdns = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.local";
            const sdp = ["m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "a=fingerprint:sha-256 test-fingerprint",
                "a=ice-ufrag:test-username", "a=ice-pwd:test-password",
                "a=candidate:1 1 udp 100 " + mdns + " 49152 typ host",
                "a=candidate:2 1 UDP 90 192.0.2.4 49153 typ srflx",
                "a=candidate:3 1 udp 80 2001:db8::4 49154 typ prflx",
                "a=end-of-candidates", ""].join(String.fromCharCode(13, 10));
            Object.assign(Peer.prototype, {
                addEventListener() {}, removeEventListener() {},
                createOffer() { return {type:"offer", sdp}; },
                createAnswer() { return {type:"answer", sdp}; },
                setLocalDescription(desc) {
                    this.localDescription = desc;
                    this.signalingState = desc.type === "offer" ? "have-local-offer" : "stable";
                    this.iceGatheringState = "complete";
                    this.onicegatheringstatechange();
                },
                setRemoteDescription(desc) { this.remoteDescription = desc; this.signalingState = "stable"; }
            });
            const diagnostics = () => seen("iceDiagnostic").map(event => event.value);
            const detail = event => seen("iceDiagnostic").find(entry => entry.value.startsWith(event + " "))?.detail;
            const messages = event => diagnostics().filter(line => line.startsWith(event + " "));
            const summary = event => {
                const lines = messages(event);
                check(lines.length === 1, "expected one log for " + event);
                return lines[0];
            };
            const counts = "host=1 srflx=1 prflx=1 ipv4=1 ipv6=1 mdns=1 unknown=0 end=1";
            await api.createOffer(++token, {});
            check(summary("ice.offer.local").endsWith(counts + " deferred=0"), "local Offer candidates");
            check(detail("ice.offer.local") === sdp, "lost the complete Offer SDP");
            await api.acceptAnswer(token, {sdp});
            check(summary("ice.answer.remote").endsWith(counts + " deferred=0"), "remote Answer candidates");
            check(detail("ice.answer.remote") === sdp, "lost the complete Answer SDP");
            pc.iceConnectionState = "checking";
            pc.oniceconnectionstatechange();
            check(summary("ice.state").includes("ice=checking"), "ICE transition");
            check(summary("ice.gathering").includes("gathering=complete"), "gathering transition");
            pc.onicecandidateerror({address:"192.0.2.4", port:49153, url:"stun:test.invalid", errorCode:701});
            check(JSON.parse(detail("ice.candidate-error")).port === 49153, "lost STUN error endpoint");
            pc.iceConnectionState = "connected";
            local.address = mdns;
            remote.address = "192.0.2.4";
            remote.port = 49153;
            pair.requestsSent = 7;
            const textChannel = channels.get("peerlink.text.v1");
            textChannel.readyState = "open";
            textChannel.onopen();
            await settle();
            await monitor();
            check(summary("ice.selected").endsWith("local=host remote=host localAddress=mdns remoteAddress=ipv4"),
                "selected pair logged once with address kinds");
            const stats = JSON.parse(detail("ice.selected"));
            check(stats.selected.remoteCandidate.address === "192.0.2.4" && stats.selected.remoteCandidate.port === 49153 &&
                stats.stats.find(entry => entry.id === pair.id).requestsSent === 7, "lost the selected endpoint or ICE checks");

            await api.createAnswer(++token, {mode:"guestScreen", sdp, deferRemoteCandidates:"1"});
            check(summary("ice.offer.remote").endsWith(counts + " deferred=1"), "deferred remote Offer candidates");
            check(summary("ice.answer.local").endsWith(counts + " deferred=0"), "local Answer candidates");
            check(!pc.remoteDescription.sdp.includes("a=candidate:"), "manual ICE was started early");
            check(detail("ice.offer.remote") === sdp && detail("ice.offer.applied") === pc.remoteDescription.sdp,
                "original and deferred SDP must both be available");
            pc.iceConnectionState = "failed";
            state("failed");
            await settle();
            check(detail("ice.failure") === "transport.udp.connection.failed" &&
                seen("iceDiagnostic").some(event => event.value.includes("trigger=failure") && JSON.parse(event.detail).stats.length),
                "failure reason or final ICE statistics missing");
            """)
    }

    private func exerciseGateway(_ scenario: String) async throws {
        let setup = """
            const listeners = new Map(), calls = [], added = [];
            const crlf = String.fromCharCode(13, 10), attr = "a=x-jika-gateway-mapping:1";
            const hint = "a=x-jika-stun-port-varies:1", portsAttr = "a=x-jika-gateway-ports:1";
            const wirePorts = (address, ports) => [portsAttr, ...ports.map(p => address + ":" + p)].join(" ");
            const stunURL = "stun:test.invalid";
            const sdp = (address, attribute = []) => ["v=0", ...attribute, "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
                "a=ice-ufrag:test", "a=fingerprint:sha-256 test", "a=candidate:1 1 udp 90 10.0.0.1 49152 typ host",
                "a=candidate:2 1 udp 70 " + address + " 5000 typ srflx raddr 0.0.0.0 rport 0", "a=end-of-candidates", ""].join(crlf);
            const own = "8.8.8.8", peer = "1.1.1.1", peerField = attr + " " + peer + ":5001";
            let plan, plans, observed = false, localSDP = sdp(own);
            fakeWindow.webkit.messageHandlers.gatewayMapping = {async postMessage(request) {
                calls.push(request);
                if (request.op === "prepare") {
                    check(request.sdp === localSDP, "native received a description other than this WebKit socket's own");
                    if (plans) return {endpoints:plans, differentPorts:observed};
                    return observed ? {endpoint:plan, differentPorts:observed} : plan;
                }
                if (request.op === "open") {
                    check(Object.keys(request).sort().join() === "count,op,token" && [1,2,3].includes(request.count),
                        "native must only receive a bounded count of its own prospective endpoints");
                } else {
                    check(Object.keys(request).sort().join() === "op,token", "passed peer-supplied endpoint to router");
                }
                return true;
            }};
            Object.assign(Peer.prototype, {
                addEventListener(name, cb) { listeners.set(name, cb); },
                removeEventListener(name) { listeners.delete(name); },
                createOffer() { return {type:"offer", sdp:localSDP}; },
                createAnswer() { return {type:"answer", sdp:localSDP}; },
                setLocalDescription(d) {
                    this.localDescription = d;
                    this.iceGatheringState = "complete";
                    this.iceConnectionState = "checking";
                    this.signalingState = d.type === "offer" ? "have-local-offer" : "stable";
                },
                setRemoteDescription(d) { this.remoteDescription = d; this.signalingState = "stable"; },
                async addIceCandidate(c) { added.push(c.candidate); }
            });
            async function offer(fields, endpoint = own + ":5001") {
                added.length = calls.length = 0;
                report = new Map();
                plan = endpoint;
                const local = await api.createOffer(++token, {stunURL});
                check(local.includes(attr + (endpoint ? " " + endpoint : "") + crlf), "missing prospective endpoint/capability");
                check(local.includes(hint + crlf) === Boolean(endpoint && observed === true), "missing or fabricated port observation");
                await api.acceptAnswer(token, {sdp:sdp(peer, fields)});
                check(!pc.remoteDescription.sdp.includes(attr) && !pc.remoteDescription.sdp.includes("x-jika-stun-port-varies") &&
                    !pc.remoteDescription.sdp.includes("x-jika-gateway-ports"),
                    "handed private SDP metadata to WebKit");
                return local;
            }
            async function settleGateway() { for (let i = 0; i < 4; i++) await settle(); }
            const operations = () => calls.map(c => c.op).join();
            const openCounts = () => calls.filter(c => c.op === "open").map(c => c.count).join();
            const addedPorts = () => added.filter(Boolean).map(c => Number(c.split(" ")[5])).join();
            """
        try await exercise(setup + "\n" + scenario)
    }

    func testGatewayFallbackUsesOnlyNegotiatedCandidateAfterDirectChecks() async throws {
        try await exerciseGateway("""
            await offer([peerField]);
            check(!pc.remoteDescription.sdp.includes("end-of-candidates"), "ended remote ICE before alternate");
            advance(5999); await settleGateway();
            check(operations() === "prepare" && !added.length, "mapped or tried alternate before direct checks");
            advance(1); await settleGateway();
            check(operations() === "prepare,open" && added.length === 2 && added[0].includes(peer + " 5001 typ srflx") &&
                added[1] === "", "missed negotiated fallback or sent end-of-candidates early");
            api.close(token);
            check(operations() === "prepare,open,stop", "did not release mapping on close");

            await offer([peerField], "");
            advance(6000); await settleGateway();
            check(operations() === "prepare" && added[0].includes(peer + " 5001"), "required both routers to support mapping");
            api.close(token);

            await offer([attr]);
            report = () => new Promise(() => {});
            advance(6000); await settleGateway();
            advance(750); await settleGateway();
            check(operations() === "prepare,open" && !added.some(c => c.startsWith("candidate:")),
                "stalled statistics prevented use of the only available router");
            api.close(token);

            await offer([peerField]);
            report = direct;
            advance(6000); await settleGateway();
            check(operations() === "prepare" && !added.some(c => c.startsWith("candidate:")), "mapped after ICE had a usable pair");
            api.close(token);

            await offer([peerField]);
            pc.iceConnectionState = "failed"; state("failed"); await settleGateway();
            check(!pc.closed && operations() === "prepare,open" && added[0].includes(peer + " 5001"),
                "discarded the negotiated candidate when direct ICE failed early");
            advance(12000); await settleGateway();
            check(pc.closed && operations() === "prepare,open,stop", "failed ICE recovery was unbounded");

            await offer([peerField]);
            pc.sctp = {transport:{state:"failed"}};
            pc.iceConnectionState = "failed"; state("failed");
            check(pc.closed && operations() === "prepare" && !added.length, "retried a DTLS failure");

            await offer([peerField]);
            pc.iceConnectionState = "connected"; listeners.get("iceconnectionstatechange")();
            advance(6000); await settleGateway();
            check(operations() === "prepare" && added.join() === "", "opened mapping on an ordinary connection");
            api.close(token);
            for (const fields of [[], [peerField, peerField], [attr + " 10.0.0.1:5001"], [attr + " " + peer + ":7000"]]) {
                await offer(fields);
                advance(6000); await settleGateway();
                check(operations() === "prepare" && !added.length && pc.remoteDescription.sdp.includes("end-of-candidates"),
                    "legacy or malformed offer/answer activated mapping");
                api.close(token);
            }

            calls.length = added.length = 0;
            const answer = await api.createAnswer(++token, {mode:"guestScreen", stunURL, sdp:sdp(peer,[peerField]), deferRemoteCandidates:"1"});
            advance(15000); await settleGateway();
            check(answer.includes(attr) && operations() === "prepare" && !added.length, "mapped while user copied their answer");
            await Promise.all([api.releaseManualGuestCandidates(token), api.releaseManualGuestCandidates(token)]);
            check(added.length === 2 && !added.includes(""), "ordinary candidates or EOC out of order");
            advance(6000); await settleGateway();
            check(operations() === "prepare,open" && added[2].includes(peer + " 5001") && added[3] === "", "manual fallback failed");
            advance(30000); await settleGateway();
            check(operations() === "prepare,open,stop", "unsuccessful fallback retained mapping");
            api.close(token);
            check(operations() === "prepare,open,stop", "released twice");
            """)
    }

    func testThreeGatewayPortsUseTheSameExchangeAndWaitForOrdinaryICE() async throws {
        try await exerciseGateway("""
            const ports = [5001,5002,5003], field = wirePorts(peer, ports);
            plans = ports.map(p => own + ":" + p);
            const localOffer = await offer([peerField,field]);
            check(localOffer.includes(wirePorts(own, ports) + crlf), "offer lost some of the native plans");
            advance(5999); await settleGateway();
            check(operations() === "prepare" && added.length === 0, "contacted router or used a reserve during ordinary checks");
            advance(1); await settleGateway();
            check(openCounts() === "3" && addedPorts() === "5001,5002,5003" && added.length === 4 && added.at(-1) === "",
                "did not deliver all peer ports before end-of-candidates or made multiple native requests");
            api.close(token);

            // A functioning ordinary route must never trigger an open even though all three were signaled.
            await offer([peerField,field]);
            pc.iceConnectionState = "connected"; listeners.get("iceconnectionstatechange")();
            advance(12000); await settleGateway();
            check(operations() === "prepare" && addedPorts() === "", "ordinary success contacted the router");
            api.close(token);

            // A single rejected WebKit candidate must not discard the rest of the list.
            const add = Peer.prototype.addIceCandidate;
            Peer.prototype.addIceCandidate = async function(c) {
                if (c.candidate.includes(peer + " 5001 typ srflx")) throw Error("unusable candidate");
                return add.call(this,c);
            };
            await offer([peerField,field]);
            advance(6000); await settleGateway();
            check(addedPorts() === "5002,5003" && added.at(-1) === "", "one rejected candidate prevented a later route");
            api.close(token);
            Peer.prototype.addIceCandidate = add;

            // The peer can reach its third mapping even if we never ask our own router to open one.
            observed = true;
            await offer([peerField,field]);
            advance(6000); await settleGateway();
            check(addedPorts() === "5001,5002,5003" && !openCounts(), "failed to check peer ports first");
            pc.iceConnectionState = "connected"; listeners.get("iceconnectionstatechange")();
            advance(5000); await settleGateway();
            check(!openCounts(), "opened local ports after the remote path connected");
            api.close(token);

            observed = false;
            plans = [];
            const empty = await offer([peerField,field], "");
            check(empty.includes(portsAttr + crlf), "peer with no local mappings failed to advertise receive support");
            advance(6000); await settleGateway();
            check(!openCounts() && addedPorts() === ports.join(), "all three remote ports require no local mapping");
            api.close(token);
            """)
    }

    func testGatewayFallbackWaitsForLateICEAndStopsTryingAfterSuccess() async throws {
        try await exerciseGateway("""
            const ports = [5001,5002,5003], field = wirePorts(peer, ports);
            plans = ports.map(p => own + ":" + p);
            async function stalled() {
                // Use the answerer so the offerer's exchange deadline cannot mask the gateway deadline.
                calls.length = added.length = 0;
                report = new Map();
                await api.createAnswer(++token, {stunURL, sdp:sdp(peer,[peerField,field])});
                advance(6000); await settleGateway();
                check(openCounts() === "3" && addedPorts() === ports.join() && added.length === 4 && added.at(-1) === "",
                    "fallback did not start with three prospective ports followed by EOC");
            }
            function failed() { pc.iceConnectionState = "failed"; state("failed"); }

            await stalled();
            advance(1000); failed(); await settleGateway();
            advance(11999); failed(); await settleGateway();
            check(!pc.closed && operations() === "prepare,open" && added.length === 4,
                "late ICE failure closed the session, reopened the router, or injected candidates twice");
            const onICE = listeners.get("iceconnectionstatechange");
            for (const ice of ["connected", "completed", "completed"]) {
                pc.iceConnectionState = ice; onICE();
            }
            advance(30000); await settleGateway();
            check(!pc.closed && operations() === "prepare,open,iceConnected" && added.length === 4,
                "ICE success must stop further router attempts once and retain the active lease");
            api.close(token); onICE();
            check(operations() === "prepare,open,iceConnected,stop", "cleanup did not stop the successful lease exactly once");

            // An early failure gets 12s even with duplicate events. A late failure fits inside the total 30s.
            for (const [delay, grace] of [[1000,12000], [25000,5000]]) {
                await stalled();
                advance(delay); failed(); await settleGateway();
                advance(grace - 1); failed(); await settleGateway();
                check(!pc.closed && operations() === "prepare,open" && added.length === 4,
                    "late failure cut short the remaining opportunity for a router to respond");
                advance(1); await settleGateway();
                check(pc.closed && operations() === "prepare,open,stop" && added.length === 4,
                    "repeated ICE failure extended the fallback deadline or restarted mapping");
            }
            """)
    }

    func testThreeGatewayPortsNegotiateWithSinglePortPeersAndValidateExtensions() async throws {
        try await exerciseGateway("""
            const ports = [5001,5002,5003], field = wirePorts(peer, ports);
            plans = ports.map(p => own + ":" + p);

            // An updated offerer can use only its first port with an old answer.
            await offer([peerField]);
            advance(6000); await settleGateway();
            check(openCounts() === "1" && addedPorts() === "5001", "legacy answer enabled unannounced ports");
            api.close(token);

            // An updated answerer only advertises the capability negotiated by the offerer.
            for (const extended of [false,true]) {
                calls.length = added.length = 0; report = new Map();
                const answer = await api.createAnswer(++token, {stunURL, sdp:sdp(peer, extended ? [peerField,field] : [peerField])});
                check(answer.includes(attr + " " + own + ":5001" + crlf) &&
                    answer.includes(portsAttr) === extended, "answer did not negotiate its capabilities with the offer");
                check(operations() === "prepare" && !added.length, "answer generation mutated gateway");
                advance(6000); await settleGateway();
                check(openCounts() === (extended ? "3" : "1") && addedPorts() === (extended ? ports.join() : "5001"),
                    "answerer used an endpoint the peer never accepted");
                api.close(token);
            }

            // Malformed extension data cannot enlarge or suppress a valid legacy fallback.
            for (const extensions of [[field,field], [wirePorts(peer,[5001,5001,5003])],
                [wirePorts(peer,[5001,5002,5003,5004])], [wirePorts(peer,[5001,9001])],
                [portsAttr + " " + peer + ":5001 8.8.4.4:5002"], [portsAttr.replace(":1",":2")],
                [wirePorts(peer,[5002,5003])]]) {
                await offer([peerField,...extensions]);
                advance(6000); await settleGateway();
                check(openCounts() === "1" && addedPorts() === "5001",
                    "invalid extension escaped legacy bounds: " + extensions.join());
                api.close(token);
            }
            await offer([field]);
            advance(6000); await settleGateway();
            check(!openCounts() && !added.length, "standalone list enabled mapping without gateway negotiation");
            api.close(token);

            // No legacy candidate is available when WebKit already advertised our first reserve as a normal UDP endpoint.
            localSDP = sdp(own).replace("a=end-of-candidates",
                "a=candidate:3 1 udp 75 " + own + " 5001 typ host" + crlf + "a=end-of-candidates");
            plans = [own + ":5002",own + ":5003"];
            const extendedOnly = await offer([peerField], "");
            check(extendedOnly.includes(wirePorts(own,[5002,5003]) + crlf), "new-only candidates missing from offer");
            advance(6000); await settleGateway();
            check(!openCounts() && addedPorts() === "5001", "opened an unannounced port for a legacy peer");
            api.close(token);
            await offer([peerField,field], "");
            advance(6000); await settleGateway();
            check(openCounts() === "2" && addedPorts() === ports.join(), "lost usable extended-only plan");
            api.close(token);
            """)
    }

    func testGatewayAlternatesRespectOrdinaryCandidateCountAndMediaScope() async throws {
        try await exerciseGateway("""
            const ports = [5001,5002,5003], field = wirePorts(peer, ports);
            plans = ports.map(p => own + ":" + p);
            for (const extraCandidates of [61,62]) {
                report = new Map(); calls.length = added.length = 0;
                await api.createOffer(++token, {stunURL});
                const ordinary = Array.from({length:extraCandidates}, (_, i) =>
                    "a=candidate:" + (100 + i) + " 1 udp 30 10.0.0.1 " + (45000 + i) + " typ host");
                const answer = sdp(peer,[peerField,field]).replace("a=end-of-candidates", ordinary.join(crlf) + crlf + "a=end-of-candidates");
                await api.acceptAnswer(token, {sdp:answer});
                advance(6000); await settleGateway();
                check(added.filter(Boolean).length <= 64 - (2 + extraCandidates), "private extension bypassed WebKit candidate budget");
                api.close(token);
            }
            calls.length = added.length = 0;
            await api.createOffer(++token, {stunURL});
            const wrongScope = sdp(peer,[peerField]).replace("a=ice-ufrag:test", field + crlf + "a=ice-ufrag:test");
            await api.acceptAnswer(token,{sdp:wrongScope});
            advance(6000); await settleGateway();
            check(!pc.remoteDescription.sdp.includes(portsAttr) && openCounts() === "1" && addedPorts() === "5001",
                "a media-scoped extension overrode session-level negotiation");
            api.close(token);
            """)
    }

    func testOnlyPositivePortVariationGivesPeerMappingAHeadStart() async throws {
        try await exerciseGateway("""
            observed = true;
            await offer([peerField]);
            advance(6000); await settleGateway();
            check(operations() === "prepare" && added[0].includes(peer + " 5001"), "did not try peer first");
            advance(3999); await settleGateway();
            check(operations() === "prepare", "opened before peer could respond");
            advance(1); await settleGateway();
            check(operations() === "prepare,open", "lost local fallback when the peer was unreachable");
            api.close(token);

            await offer([peerField]);
            advance(6000); await settleGateway();
            pc.iceConnectionState = "failed"; state("failed"); await settleGateway();
            check(!pc.closed && operations() === "prepare,open", "discarded pending local mapping on ICE failure");
            advance(12000); await settleGateway();
            check(pc.closed && operations() === "prepare,open,stop", "failed hinted fallback was unbounded");

            await offer([peerField]);
            advance(6000); await settleGateway();
            pc.iceConnectionState = "connected"; listeners.get("iceconnectionstatechange")();
            advance(5000); await settleGateway();
            check(operations() === "prepare", "opened after the peer's mapping worked");
            api.close(token);

            await offer([peerField]);
            advance(6000); await settleGateway();
            report = direct;
            advance(4000); await settleGateway();
            check(operations() === "prepare", "ignored an already successful pair while awaiting ICE state");
            api.close(token);

            await offer([peerField]);
            advance(6000); await settleGateway();
            api.close(token); advance(5000); await settleGateway();
            check(operations() === "prepare", "opened after cancellation");

            for (const remote of [[peerField,hint], [attr]]) {
                await offer(remote);
                advance(6000); await settleGateway();
                check(operations() === "prepare,open", "delayed when both ports vary or remote cannot map");
                api.close(token);
            }
            await offer([peerField,hint,hint]);
            advance(6000); await settleGateway();
            check(operations() === "prepare", "accepted duplicate remote hints");
            api.close(token);

            observed = false;
            await offer([peerField,hint]);
            advance(6000); await settleGateway();
            check(operations() === "prepare,open", "peer hint or absent local observation delayed local fallback");
            api.close(token);
            """)
    }

    func testForegroundReplacesSuspendedStatsRequestAndBoundsTheFreshLookup() async throws {
        try await exercise("""
            await start();
            let releaseOld;
            report = () => new Promise(resolve => { releaseOld = resolve; });
            const old = monitor();
            advance(150000);
            report = direct;
            api.refreshRegisteredRoute(token);
            await settle();
            releaseOld(new Map()); await old;
            advance(3000);
            check(!seen("routePaused").length && !pc.closed, "late stale stats paused the fresh route");

            let releaseStuck;
            report = () => new Promise(resolve => { releaseStuck = resolve; });
            api.refreshRegisteredRoute(token);
            advance(2001);
            check(seen("routePaused").length === 1 && !pc.closed, "hang did not enter normal route recovery");
            report = direct;
            await monitor();
            releaseStuck(new Map()); await settle();
            advance(35000);
            check(seen("connected").length === 2 && !seen("failed").length && !pc.closed, "route did not recover");
            return true;
            """)
    }

    func testOnlyDisplayLifecycleSurvivesRouteInterruption() async throws {
        try await exercise("""
            await start();
            const terminal = channels.get("peerlink.terminal.v1");
            const send = kind => api.sendTerminal(token, {text:frame(kind,{id:"old",newID:"new"})});
            state("disconnected");
            await send("suspendOutput");
            await send("input");
            await send("resumeOutput");
            await send("requestAlertTabs");
            await send("openTab");
            await send("closeTab");
            check(!terminal.sent.length, "sent on an interrupted route");
            state("connected"); await settle();
            const sent = terminal.sent.map(text => Object.keys(JSON.parse(text))[0]);
            check(sent.join(",") === "suspendOutput,resumeOutput,requestAlertTabs", "incorrect replay " + sent);
            return true;
            """)
    }

    func testRegisteredScreenWaitsForChannelResetAndRechecksPermission() async throws {
        try await exercise("""
            const makeID = n => [String(n).padStart(8, "0"), "abcd", "4abc", "8abc", "f".repeat(12)].join("-");
            const grant = makeID(1), firstID = makeID(2), nextID = makeID(3), newestID = makeID(4);
            const label = id => "jika-screen/" + grant + "/" + id;
            const sendGrant = value => channels.get("peerlink.text.v1").onmessage({
                data: new TextEncoder().encode("screen-grant:" + value).buffer
            });
            const open = id => Promise.resolve(api.openRegisteredScreen(token, {id, grant})).then(() => true, () => false);
            for (const scenario of ["normal", "cancel", "withdraw", "differentGrant", "route", "timeout", "newer", "regrant", "recovered", "replace"]) {
                await start();
                sendGrant(grant);
                check(await open(firstID), "initial open");
                const previous = channels.get(label(firstID));
                previous.readyState = "open"; previous.onopen();
                const listeners = new Set();
                previous.addEventListener = (name, cb) => { if (name === "close") listeners.add(cb); };
                previous.removeEventListener = (name, cb) => listeners.delete(cb);
                previous.close = () => { previous.readyState = "closing"; };
                const notify = () => {
                    previous.readyState = "closed";
                    previous.onclose();
                    for (const callback of [...listeners]) callback();
                };
                api.closeRegisteredScreen(token, {id: firstID});
                const pending = open(nextID);
                check(!channels.has(label(nextID)), "created a stream during the reset");
                let later;
                if (scenario === "cancel") api.closeRegisteredScreen(token, {id: nextID});
                if (scenario === "withdraw") sendGrant("");
                if (scenario === "differentGrant") sendGrant(makeID(5));
                if (scenario === "route") state("disconnected");
                if (scenario === "regrant") { sendGrant(""); sendGrant(grant); }
                if (scenario === "recovered") { state("disconnected"); state("connected"); await settle(); }
                if (scenario === "replace") await start();
                if (scenario === "newer") later = open(newestID);
                if (scenario === "timeout") { advance(1501); await settle(); }
                notify();
                check(!listeners.size, "close listener leaked");
                const expected = scenario === "normal";
                check((await pending) === expected, "unexpected promise result " + scenario);
                check(channels.has(label(nextID)) === expected, "unexpected stream " + scenario);
                if (later) check(await later && channels.has(label(newestID)), "newest open lost");
            }
            return true;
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

    func testTextAndDeviceNameFramesBeyondTheReceiveBudgetAreDroppedWithoutClosing() async throws {
        try await exercise("""
            await start("registered", "answer");
            const text = channels.get("peerlink.text.v1");
            for (let i = 0; i < 20; i++) text.onmessage({data: "a" + i});
            check(seen("message").map(e => e.value).join() === "a0,a1,a2,a3,a4,a5,a6,a7", "text burst was not limited to eight messages");
            advance(1000);
            for (let i = 0; i < 20; i++) text.onmessage({data: "b" + i});
            check(seen("message").map(e => e.value).slice(8).join() === "b0,b1", "text budget did not refill at two per second");
            check(text.readyState === "open" && !pc.closed && !seen("failed").length, "excess text ended the connection");

            const names = channel("jika-device-name-v1");
            pc.ondatachannel({channel: names});
            names.readyState = "open"; names.onopen();
            api.sendDisplayName(token, {name: "Mac"});
            for (let i = 0; i < 20; i++) names.onmessage({data: i % 2 ? "B" : "A"});
            check(seen("peerDisplayName").map(e => e.value).join() === "A,B,A,B,A,B", "name burst was not limited to six changes");
            advance(2000);
            names.onmessage({data: "C"}); names.onmessage({data: "D"});
            check(seen("peerDisplayName").map(e => e.value).slice(6).join() === "C", "name budget did not refill at one per two seconds");
            check(names.readyState === "open" && names.sent.join() === "Mac" && !pc.closed && !seen("failed").length,
                  "excess names closed the channel");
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

    func testClipboardChannelRequiresCurrentRegisteredControlAndRejectsStaleSubscriptions() async throws {
        try await exercise("""
            await start("registered", "answer");
            const screenGrant = "11111111-1111-4111-8111-111111111111", id = "22222222-2222-4222-8222-222222222222";
            const grant = "33333333-3333-4333-8333-333333333333";
            const open = (scope, revision) => {
                const item = channel("jika-screen-clipboard-v1/" + scope);
                Object.assign(item, {protocol: String(revision), readyState: "open"});
                pc.ondatachannel({channel: item});
                return item;
            };
            api.setRegisteredScreenGrant(token, {grant:screenGrant});
            const screen = channel("jika-screen/" + screenGrant + "/" + id);
            pc.ondatachannel({channel:screen}); screen.readyState = "open"; screen.onopen();
            api.acceptRegisteredScreen(token, {id, grant:screenGrant});
            const control = channels.get("jika-screen-control/" + id);
            control.readyState = "open"; control.onopen();
            check(open(grant, 1).readyState === "closed", "view-only session could read the clipboard");
            api.setGuestControlGrant(token, {grant, clipboard:"1"});
            check(open(screenGrant, 1).readyState === "closed", "accepted screen grant in place of control grant");
            const initial = open(grant, 2);
            initial.onopen();
            check(seen("guestClipboardOpened").length === 1 && seen("guestClipboardOpened")[0].screenID === id,
                  "open event restarted clipboard tracking or lost its scope");
            const active = open(grant, 3);
            check(initial.readyState === "closed" && open(grant, 2).readyState === "closed", "accepted stale subscription");
            api.closeClipboard(token, {grant, revision:"2"});
            active.onmessage({data:"sample"});
            check(seen("guestClipboardFrame").at(-1)?.clipboardRevision === 3, "stale close stopped the active session");
            // A viewer that hides the screen pauses only its video. The clipboard keeps syncing.
            const activity = channels.get("jika-viewer-activity/" + id);
            activity.onmessage({data:"paused"});
            active.onmessage({data:"while hidden"});
            check(active.readyState === "open" && seen("guestClipboardFrame").at(-1)?.value === "while hidden",
                  "a paused viewer stopped the clipboard");
            activity.onmessage({data:"viewing"});
            api.setRegisteredScreenGrant(token, {grant:""});
            active.onmessage({data:"late"});
            check(active.readyState === "closed" && seen("guestClipboardFrame").length === 2, "clipboard outlived screen");
            """)
    }

    func testViewerMicrophoneWaitsForHostBeforeSendingAndStopsOnChannelLoss() async throws {
        try await exercise("""
            await start("guestScreen", "offer");
            const screen = channels.get("jika-guest-screen-v2");
            const requestLabel = "jika-mic-request-v1/guest", mediaLabel = "jika-mic-pcm-v1/guest";
            const request = (enabled, revision) => api.requestScreenMicrophone(token, {enabled, revision:String(revision)});
            const media = revision => {
                const ch = channel(mediaLabel);
                Object.assign(ch, {protocol:String(revision), ordered:false, maxRetransmits:0, readyState:"open"});
                pc.ondatachannel({channel:ch});
                return ch;
            };
            screen.onmessage({data:"screen-started-v1"});
            check(!channels.has(requestLabel) && media(1).readyState === "closed", "host activated idle iPhone microphone");
            request("1", 1);
            const declined = channels.get(requestLabel);
            declined.readyState = "open"; declined.onopen();
            check(!seen("guestScreenMicrophoneAccepted").length, "started recording before host approval");
            declined.close();
            check(seen("guestScreenMicrophoneUnavailable").at(-1)?.microphoneRevision === 1 && screen.readyState === "open",
                  "old host declining microphone interrupted video");
            request("1", 2);
            const second = channels.get(requestLabel);
            second.readyState = "open"; second.onopen();
            check(media(1).readyState === "closed", "stale acceptance started another request");
            const accepted = media(2);
            check(seen("guestScreenMicrophoneAccepted").at(-1)?.microphoneRevision === 2, "missed current host approval");
            check(!channels.has("jika-mic-status-v1/guest"), "viewer opened a legacy channel");
            const packet = btoa("Q".repeat(640));
            api.sendScreenMicrophonePacket(token, {packet, revision:"1"});
            api.sendScreenMicrophonePacket(token, {packet, revision:"2"});
            check(accepted.sent.length === 1 && new Uint8Array(accepted.sent[0]).length === 644, "invalid media frame");
            accepted.bufferedAmount = 9 * 644;
            api.sendScreenMicrophonePacket(token, {packet, revision:"2", sequence:7});
            accepted.bufferedAmount = 10 * 644;
            api.sendScreenMicrophonePacket(token, {packet, revision:"2", sequence:8});
            accepted.bufferedAmount = 0;
            api.sendScreenMicrophonePacket(token, {packet, revision:"2"});
            api.sendScreenMicrophonePacket(token, {packet, revision:"2", sequence:0xffffffff});
            api.sendScreenMicrophonePacket(token, {packet, revision:"2"});
            check(accepted.sent.map(frame => new DataView(frame).getUint32(0)).join() === "1,7,9,4294967295,0",
                  "lost capture clock, congestion gap or rollover");
            for (const sequence of [-1, 0x100000000, 2.5, "4"]) {
                let rejected = false;
                try { api.sendScreenMicrophonePacket(token, {packet, revision:"2", sequence}); }
                catch { rejected = true; }
                check(rejected, "accepted an invalid capture sequence");
            }
            accepted.close();
            check(second.readyState === "closed" && seen("guestScreenMicrophoneUnavailable").at(-1)?.microphoneRevision === 2,
                  "host revocation left microphone enabled");
            request("1", 3);
            request("0", 4);
            check(media(3).readyState === "closed", "late acceptance activated disabled microphone");
            request("1", 5);
            advance(15001);
            check(channels.get(requestLabel).readyState === "closed" && seen("guestScreenMicrophoneUnavailable").at(-1)?.microphoneRevision === 5,
                  "unanswered request left capture armed");
            check(seen("guestScreenMicrophoneUnavailable").at(-1).value === "timeout", "timeout looked like a host rejection");
            request("1", 6);
            const current = channels.get(requestLabel);
            current.readyState = "open"; current.onopen();
            second.onmessage({data:"stopped"});
            check(current.readyState === "open", "a delayed reason stopped a new request");
            current.onmessage({data:"permission"});
            const failure = seen("guestScreenMicrophoneUnavailable").at(-1);
            check(failure.microphoneRevision === 6 && failure.value === "permission" && current.readyState === "closed",
                  "lost the current reason");
            request("1", 7);
            channels.get(requestLabel).onmessage({data:"unknown reason"});
            check(seen("guestScreenMicrophoneUnavailable").at(-1).value === "", "untrusted reason reached the viewer");
            screen.onmessage({data:"screen-stopped-v1"});
            request("1", 8);
            check(seen("guestScreenMicrophoneUnavailable").at(-1).value === "screen", "lost local screen eligibility reason");
            """)
    }

    func testMicrophoneReceiverRequiresCurrentScreenAndHostAcceptance() async throws {
        try await exercise("""
            await start("registered", "answer");
            const grant = "11111111-1111-4111-8111-111111111111", id = "22222222-2222-4222-8222-222222222222";
            const request = (scope, rev) => {
                const ch = channel("jika-mic-request-v1/" + scope);
                Object.assign(ch, {protocol:String(rev), readyState:"open"});
                pc.ondatachannel({channel:ch});
                return ch;
            };
            const mediaName = "jika-mic-pcm-v1/" + id;
            const accept = (allowed, rev) => api.acceptScreenMicrophone(token, {allowed, revision:String(rev)});
            api.setRegisteredScreenGrant(token, {grant});
            const screen = channel("jika-screen/" + grant + "/" + id);
            pc.ondatachannel({channel:screen}); screen.readyState = "open"; screen.onopen();
            check(request(id, 1).readyState === "closed", "microphone request before screen approval");
            api.acceptRegisteredScreen(token, {id, grant});
            check(request("guest", 1).readyState === "closed", "accepted wrong scope");
            const denied = request(id, 2);
            check(seen("guestScreenMicrophoneRequest").at(-1)?.value === "1" && !channels.has(mediaName), "auto-accepted microphone");
            accept("0", 2);
            check(denied.readyState === "closed" && seen("guestScreenMicrophoneRequest").at(-1)?.value === "0", "denial left request alive");
            const control = request(id, 3);
            accept("1", 2);
            check(!channels.has(mediaName), "late host decision approved a new request");
            accept("1", 3);
            const mic = channels.get(mediaName);
            mic.readyState = "open"; mic.onopen();
            // Build 163 opens an optional channel after acceptance.
            const legacy = channel("jika-mic-status-v1/" + id);
            Object.assign(legacy, {protocol:"3", readyState:"open"});
            pc.ondatachannel({channel:legacy});
            check(legacy.readyState === "closed" && control.readyState === "open" && mic.readyState === "open",
                  "rejecting the legacy channel interrupted the microphone");
            const bytes = seq => { const f = new Uint8Array(644); new DataView(f.buffer).setUint32(0,seq); return f.buffer; };
            for (const seq of [3, 3, 2, 4]) mic.onmessage({data:bytes(seq)});
            const delivered = seen("guestScreenMicrophonePacket");
            check(delivered.map(frame => frame.microphoneSequence).join() === "3,2,4" &&
                  delivered.every(frame => frame.screenID === id && frame.microphoneRevision === 3 && atob(frame.value).length === 640),
                  "lost reordered frame or accepted duplicate/wrong scope");
            api.setRegisteredScreenGrant(token, {grant:""});
            mic.onmessage({data:bytes(5)});
            check(seen("guestScreenMicrophonePacket").length === 3 && mic.readyState === "closed" &&
                  control.readyState === "closed",
                  "revoked screen leaked microphone audio");
            await start("guestScreen", "answer");
            check(request("guest",1).readyState === "closed", "unshared guest microphone approved");
            api.setGuestScreenAvailable(token, {available:"1"});
            const pending = request("guest",2);
            state("disconnected");
            check(pending.readyState === "closed" && seen("guestScreenMicrophoneRequest").at(-1)?.value === "0",
                  "route loss retained microphone request");
            """)
    }

    func testMicrophoneLatePacketsShareOneBoundedWindowAcrossWrap() async throws {
        try await exercise("""
            await start("guestScreen", "answer");
            api.setGuestScreenAvailable(token, {available:"1"});
            const open = revision => {
                const request = channel("jika-mic-request-v1/guest");
                Object.assign(request, {protocol:revision, readyState:"open"});
                pc.ondatachannel({channel:request});
                api.acceptScreenMicrophone(token, {allowed:"1", revision});
                const mic = channels.get("jika-mic-pcm-v1/guest");
                mic.readyState = "open"; mic.onopen();
                return mic;
            };
            const send = (mic, sequence) => {
                const frame = new Uint8Array(644);
                new DataView(frame.buffer).setUint32(0, sequence);
                frame[4] = sequence & 255;
                mic.onmessage({data:frame.buffer});
            };
            const first = open("1");
            const packets = () => seen("guestScreenMicrophonePacket");
            for (const n of [0xffffffff, 1, 0, 1, 0xffffffff, 0xffffff93, 0xffffff94]) send(first, n);
            check(packets().map(p => p.microphoneSequence).join() === "4294967295,1,0,4294967188",
                  "lost wrapped frame or accepted a stale replay");
            const next = open("2");
            send(first, 2);
            for (let n = 110; n > 0; n--) {
                send(next, n);
                send(next, n);
            }
            for (let n = 111; n <= 200; n++) send(next, n);
            const burst = packets().slice(4);
            check(burst.length === 110 && burst.every((p, i) => p.microphoneRevision === 2 &&
                  p.microphoneSequence === 110 - i && atob(p.value).charCodeAt(0) === 110 - i),
                  "duplicate or stale frames spent the current window's credit");
            advance(100);
            for (let n = 201; n < 231; n++) send(next, n);
            check(packets().length === 126 && packets().at(-1).microphoneSequence === 212, "unexpected sustained microphone credit");
            state("disconnected");
            send(next, 213);
            check(next.readyState === "closed" && packets().length === 126, "received a packet after disconnection");
            """)
    }

    func testMicrophoneRejectionStopsMediaImmediatelyAndLetsViewerReadReason() async throws {
        try await exercise("""
            await start("guestScreen", "answer");
            api.setGuestScreenAvailable(token, {available:"1"});
            const request = revision => {
                const ch = channel("jika-mic-request-v1/guest");
                Object.assign(ch, {protocol:String(revision), readyState:"open"});
                pc.ondatachannel({channel:ch});
                return ch;
            };
            const initial = request(1);
            api.acceptScreenMicrophone(token, {allowed:"1", revision:"1"});
            const media = channels.get("jika-mic-pcm-v1/guest");
            media.readyState = "open"; media.onopen();
            api.acceptScreenMicrophone(token, {allowed:"0", revision:"1", reason:"device"});
            const late = new Uint8Array(644);
            new DataView(late.buffer).setUint32(0, 1);
            media.onmessage({data:late.buffer});
            check(initial.sent.join() === "device" && initial.readyState === "open" && media.readyState === "open",
                  "channel reset can race microphone failure delivery");
            check(!seen("guestScreenMicrophonePacket").length && seen("guestScreenMicrophoneRequest").at(-1).value === "0",
                  "media reached a revoked host");
            const next = request(2);
            advance(2001);
            check(initial.readyState === "closed" && media.readyState === "closed" && next.readyState === "open",
                  "missing acknowledgement leaked channels or closed the new request");
            api.acceptScreenMicrophone(token, {allowed:"0", revision:"2", reason:"unrecognized"});
            check(!next.sent.length && next.readyState === "closed", "unrecognized reason reached the peer");
            """)
    }

    func testScreenAudioIsOptInAndOldHostCanDeclineIndependently() async throws {
        try await exercise("""
            await start("guestScreen", "offer");
            const screen = channels.get("jika-guest-screen-v2"), name = "jika-screen-audio-v1/guest";
            const request = (enabled, revision) => api.requestScreenAudio(token, {enabled, revision: String(revision)});
            screen.onmessage({data: "screen-started-v1"});
            check(!channels.has(name), "opened audio by default");
            request("1", 1);
            const refused = channels.get(name);
            refused.close();
            check(seen("guestScreenAudioUnavailable").at(-1)?.value === "1" && screen.readyState === "open",
                  "an older host declining audio interrupted video");
            request("1", 2);
            const audio = channels.get(name);
            check(!audio.ordered && audio.maxRetransmits === 0, "audio used reliable delivery");
            audio.readyState = "open"; audio.onopen();
            const sample = sequence => new Uint8Array([0, 0, 0, sequence, 65]).buffer;
            audio.onmessage({data: sample(2)});
            audio.onmessage({data: sample(1)});
            const packets = seen("guestScreenAudioPacket");
            check(packets.map(p => p.audioSequence).join() === "2,1" &&
                  packets.every(p => p.value === "QQ==" && p.audioRevision === 2),
                  "lost reorderable audio or its sequence before playout");
            request("0", 3);
            audio.onmessage({data: sample(3)});
            check(audio.readyState === "closed" && seen("guestScreenAudioPacket").length === 2, "played audio after OFF");
            request("1", 4);
            request("0", 3);
            const current = channels.get(name);
            check(current.readyState === "connecting", "stale toggle closed the new request");
            advance(8001);
            check(current.readyState === "closed" && seen("guestScreenAudioUnavailable").at(-1)?.value === "4",
                  "unanswered request left the switch enabled");
            """)
    }

    func testScreenAudioBurstAllowsOneJitterWindowButStillLimitsSustainedTraffic() async throws {
        try await exercise("""
            await start("guestScreen", "offer");
            channels.get("jika-guest-screen-v2").onmessage({data:"screen-started-v1"});
            api.requestScreenAudio(token, {enabled:"1", revision:"1"});
            const audio = channels.get("jika-screen-audio-v1/guest");
            audio.readyState = "open"; audio.onopen();
            const send = n => audio.onmessage({data:new Uint8Array([0, 0, 0, n, 65]).buffer});
            for (let n = 110; n > 0; n--) send(n);
            for (let n = 111; n < 200; n++) send(n);
            const packets = seen("guestScreenAudioPacket");
            check(packets.length === 110 && packets.every((p,i) => p.audioSequence === 110-i),
                  "lost a recoverable burst or exceeded the native window");
            advance(100);
            for (let n = 200; n < 230; n++) send(n);
            check(seen("guestScreenAudioPacket").length === 122, "unexpected sustained audio credit");
            """)
    }

    func testScreenAudioRequiresAcceptedSharingAndStopsOnRevocation() async throws {
        try await exercise("""
            const openAudio = (scope, revision) => {
                const audio = channel("jika-screen-audio-v1/" + scope);
                Object.assign(audio, {ordered:false, maxRetransmits:0, protocol:String(revision), readyState:"open"});
                pc.ondatachannel({channel:audio});
                return audio;
            };
            await start("guestScreen", "answer");
            check(openAudio("guest", 1).readyState === "closed", "guest audio authorized before sharing");
            api.setGuestScreenAvailable(token, {available:"1"});
            const first = openAudio("guest", 2);
            check(seen("guestScreenAudioRequested").at(-1)?.value === "1", "host missed audio opt-in");
            api.sendScreenAudioPacket(token, {packet:"QQ==", revision:"2"});
            check(new Uint8Array(first.sent[0]).join() === "0,0,0,1,65", "invalid audio frame");
            first.bufferedAmount = 50000;
            api.sendScreenAudioPacket(token, {packet:"QQ==", revision:"2"});
            check(first.sent.length === 1, "slow path queued stale audio");
            first.bufferedAmount = 0;
            api.sendScreenAudioPacket(token, {packet:"QQ==", revision:"1", advance:5});
            api.sendScreenAudioPacket(token, {packet:"QQ==", revision:"2", advance:3});
            check(new Uint8Array(first.sent[1]).join() === "0,0,0,5,65", "lost capture or congestion gap");
            api.setGuestScreenAvailable(token, {available:"0"});
            check(first.readyState === "closed" && seen("guestScreenAudioRequested").at(-1)?.value === "0",
                  "capture outlived guest sharing");
            await start("registered", "answer");
            const grant = "11111111-1111-4111-8111-111111111111", id = "22222222-2222-4222-8222-222222222222";
            api.setRegisteredScreenGrant(token, {grant});
            const screen = channel("jika-screen/" + grant + "/" + id);
            pc.ondatachannel({channel: screen}); screen.readyState = "open"; screen.onopen();
            check(openAudio(id, 1).readyState === "closed", "accepted audio before native screen approval");
            api.acceptRegisteredScreen(token, {id, grant});
            check(openAudio("guest", 2).readyState === "closed", "accepted wrong screen scope");
            const audio = openAudio(id, 3);
            check(openAudio(id, 2).readyState === "closed" && audio.readyState === "open",
                  "delayed older opt-in superseded current audio");
            state("disconnected");
            check(audio.readyState === "closed", "capture survived loss of a verified route");
            state("connected"); await settle();
            const recovered = openAudio(id, 4);
            check(recovered.readyState === "open", "could not opt in on recovered route");
            api.setRegisteredScreenGrant(token, {grant:""});
            check(recovered.readyState === "closed" && seen("guestScreenAudioRequested").at(-1)?.screenID === id,
                  "registered screen revocation left audio running");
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

    func testVideoBridgeRoundTripsMultipleChunksWithCurrentAndLegacyWebKit() async throws {
        try await exercise("""
            const screen = "jika-guest-screen-v2";
            const bytes = Array.from({length: 26002}, (_, i) => String.fromCharCode((i * 37) & 255)).join("");
            const packet = btoa(bytes);
            for (const legacy of [false, true]) {
                if (legacy) {
                    Uint8Array.fromBase64 = undefined;
                    Uint8Array.prototype.toBase64 = undefined;
                }
                await start("guestScreen", "answer");
                for (const keyFrame of ["1", "0"]) {
                    check(api.sendGuestVideoPacket(token, {packet, keyFrame}) === "delivered", "video not sent");
                }
                const chunks = channels.get(screen).sent.filter(data => data instanceof ArrayBuffer);
                check(chunks.length === 6, "changed v2 chunk boundaries");
                await start("guestScreen", "offer");
                for (const data of chunks) channels.get(screen).onmessage({data});
                const frames = seen("guestVideoPacket");
                check(frames.length === 2 && frames.every(frame => frame.value === packet), "video contents changed");
                check(frames[0].videoKeyFrame === true && frames[1].videoKeyFrame === false, "lost keyframe flag");
            }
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
            const ordinary = JSON.parse(host.sent.at(-1));
            check(!ordinary.directTrackpad && !ordinary.threeFingerTrackpad, "ordinary host advertised a trackpad");
            check(ordinary.definitionInput === true, "host failed to advertise held keyboard input");
            api.setGuestControlGrant(token, {grant: next, directTrackpad: "1"});
            const enabled = host.sent.at(-1);
            const capable = JSON.parse(enabled);
            check(capable.directTrackpad === true && capable.threeFingerTrackpad === true, "capable host was not advertised");
            api.setGuestControlGrant(token, {grant: next, directTrackpad: "0"});
            const withdrawn = host.sent.at(-1);
            check(!JSON.parse(withdrawn).directTrackpad && !JSON.parse(withdrawn).threeFingerTrackpad,
                  "host did not withdraw failed device");
            await start("guestScreen");
            const viewer = channels.get("jika-guest-control-v1");
            viewer.onmessage({data: enabled});
            const latest = () => seen("guestControlGrant").at(-1);
            check(latest()?.definitionInput === true, "viewer lost the host's keyboard capability");
            check(latest()?.directTrackpad && latest()?.threeFingerTrackpad, "viewer lost advertised capability");
            viewer.onmessage({data: withdrawn});
            check(latest()?.value === next && !latest().directTrackpad && !latest().threeFingerTrackpad,
                  "device failure did not preserve ordinary control");
            viewer.onmessage({data: JSON.stringify({type: "grant", grant, directTrackpad: true})});
            check(latest()?.definitionInput === false, "legacy host inherited the previous keyboard capability");
            check(latest()?.value === grant && latest().directTrackpad && !latest().threeFingerTrackpad,
                  "legacy trackpad host should support only four contacts");
            viewer.onmessage({data: JSON.stringify({type: "grant", grant: ""})});
            check(latest()?.value === "" && !latest().directTrackpad && !latest().threeFingerTrackpad,
                  "revoke retained direct capability");
            viewer.onmessage({data: JSON.stringify({type: "grant", grant})});
            check(latest()?.value === grant && !latest().directTrackpad && !latest().threeFingerTrackpad,
                  "older host inherited direct capability");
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
