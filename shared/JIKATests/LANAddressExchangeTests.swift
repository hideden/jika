import WebKit
import XCTest

@MainActor
final class LANAddressExchangeTests: XCTestCase {
    private final class PageReady: NSObject, WKNavigationDelegate {
        let loaded = XCTestExpectation(description: "Test page loaded")
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
    }

    func testBothEndpointsDiscloseOnlyFreshSolicitedInterfaceAddresses() async throws {
        let page = try XCTUnwrap(Bundle.main.url(forResource: "transport", withExtension: "html"))
        let source = try String(contentsOf: page, encoding: .utf8)
        let web = WKWebView(), delegate = PageReady()
        web.navigationDelegate = delegate
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        await fulfillment(of: [delegate.loaded], timeout: 10)
        defer { web.navigationDelegate = nil }
        let status = try await web.callAsyncJavaScript("""
            try {
            const source = new DOMParser().parseFromString(html, "text/html").querySelector("script").textContent;
            const check = (ok, label) => { if (!ok) throw Error(label); };
            let now = 100000;
            const Clock = class extends Date { static now() { return now; } };
            function peer(offerer, mode, localType, remoteType) {
                const events = [], channels = new Map();
                const name = "12345678-1234-4234-8234-12345678901";
                const localName = name + (offerer ? "0" : "1") + ".local";
                const remoteName = name + (offerer ? "1" : "0") + ".local";
                const remote = {id:"r", protocol:"udp", candidateType:remoteType, type:"remote-candidate",
                                foundation:"1", priority:100,
                                address:remoteType === "host" ? remoteName : undefined, port:offerer ? 5601 : 5600};
                const local = {...remote, id:"l", candidateType:localType, type:"local-candidate",
                               address:localType === "host" ? localName : undefined, port:offerer ? 5600 : 5601};
                const pair = {id:"p", type:"candidate-pair", nominated:true, state:"succeeded",
                              localCandidateId:"l", remoteCandidateId:"r"};
                const report = new Map([pair, local, remote].map(x => [x.id, x]));
                const makeChannel = label => {
                    const c = {label, readyState:"open", bufferedAmount:0, ordered:true,
                               maxRetransmits:null, maxPacketLifeTime:null, sent:[],
                               send(data) { this.sent.push(data); }, close() { this.readyState = "closed"; this.onclose?.(); }};
                    channels.set(label, c); return c;
                };
                function sdp(first) {
                    const host = name + (first ? "0" : "1") + ".local";
                    return ["m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "a=fingerprint:sha-256 test",
                            "a=ice-ufrag:" + (first ? "first" : "second"),
                            "a=candidate:1 1 udp 100 " + host + (first ? " 5600" : " 5601") + " typ host",
                            "a=candidate:2 1 udp 80 " + (first ? "2400::ab 28888" : "2400::cd 29999") + " typ srflx"].join(String.fromCharCode(13, 10));
                }
                let pc, monitor;
                const Peer = class extends EventTarget {
                    constructor() {
                        super(); pc=this; this.connectionState="connected";
                        this.iceGatheringState="complete"; this.signalingState="stable";
                    }
                    getStats() { return report; }
                    createDataChannel(label) { return makeChannel(label); }
                    createOffer() { return {type:"offer", sdp:sdp(true)}; }
                    createAnswer() { return {type:"answer", sdp:sdp(false)}; }
                    setLocalDescription(value) {
                        this.currentLocalDescription = this.localDescription = value;
                        this.signalingState = value.type === "offer" ? "have-local-offer" : "stable";
                    }
                    setRemoteDescription(value) { this.currentRemoteDescription = value; this.signalingState = "stable"; }
                    close() {}
                };
                const target = {webkit:{messageHandlers:{peerEvents:{postMessage: e => events.push(e)}}}};
                new Function("window","RTCPeerConnection","Date","setInterval","clearInterval",source)(
                    target, Peer, Clock, cb => { monitor = cb; return 1; }, () => {});
                const api = target.jika;
                const incoming = label => pc.ondatachannel({channel:makeChannel(label)});
                let ready;
                if (offerer) {
                    ready = api.createOffer(1, {mode}).then(() => api.acceptAnswer(1, {sdp:sdp(false)}));
                } else {
                    ready = api.createAnswer(1, {mode, sdp:sdp(true)});
                    incoming(mode === "guestScreen" ? "jika-guest-screen-v2" : "peerlink.text.v1");
                    incoming("jika-device-name-v1"); incoming("jika-lan-info-v1");
                }
                function changePair() {
                    report.delete(pair.id);
                    pair.id += "-next";
                    report.set(pair.id, pair);
                    return monitor();
                }
                return {api, events, channels, monitor: () => monitor(), changePair, report, pair, remote, local, pc, ready,
                        ownerEndpoint: async () => JSON.parse(await api.connectionStatistics(1)).peerSelectedLocalCandidate,
                        observedEndpoint: async () => JSON.parse(await api.connectionStatistics(1)).peerObservedLocalCandidate,
                        endpoint: async () => JSON.parse(await api.connectionStatistics(1)).remoteCandidate,
                        addresses: async () => JSON.parse(await api.connectionStatistics(1)).remoteLANAddresses};
            }
            async function run(mode, localType, remoteType) {
                const a = peer(true, mode, localType, remoteType), b = peer(false, mode, remoteType, localType);
                await Promise.all([a.ready, b.ready]);
                await a.monitor(); await b.monitor();
                a.api.sendDisplayName(1,{name:"a"});
                const channel = side => side.channels.get("jika-lan-info-v1");
                const deliver = (from,to) => channel(to).onmessage({data:channel(from).sent.shift()});
                const requests = side => side.events.filter(e => e.event === "lanAddressesRequested");
                const addresses = ["192.168.2.20","fd00::2"];
                const reply = (side,id) => side.api.replyLANAddresses(1, {requestID:id, addresses:JSON.stringify(addresses),
                                          selectedHost:side.local.address, selectedIP:addresses[0]});
                a.api.requestLANAddresses(1);
                check(!channel(a).sent.length, "requested before peer acceptance");
                channel(b).onmessage({data:JSON.stringify({type:"request", id:crypto.randomUUID()})});
                check(!requests(b).length, "answered before local acceptance");
                b.api.sendDisplayName(1,{name:"b"});
                for (const [from,to] of [[a,b],[b,a]]) {
                    to.channels.get("jika-device-name-v1").onmessage({data:from.channels.get("jika-device-name-v1").sent.shift()});
                }
                for (const [from,to] of [[a,b],[b,a]]) {
                    from.api.requestLANAddresses(1);
                    from.api.requestLANAddresses(1);
                    check(channel(from).sent.length === 1, "duplicate request");
                    channel(from).onmessage({data:JSON.stringify({type:"response", id:crypto.randomUUID(), addresses})});
                    check(await from.addresses() === undefined, "unsolicited result");
                    deliver(from,to);
                    const id = requests(to).at(-1).value;
                    check(await to.api.localLANSelection(1, {requestID:id}) === (to.local.address || ""), "local resolution was not scoped to the selected host");
                    check(await to.api.localLANSelection(1, {requestID:crypto.randomUUID()}) === "", "resolved an unsolicited host");
                    await reply(to, crypto.randomUUID());
                    check(!channel(to).sent.length, "unmatched native reply");
                    await reply(to,id); deliver(to,from);
                    check((await from.addresses()).join() === addresses.join(), "missing complete response");
                    check((await from.endpoint()).address === (from.remote.candidateType === "host" ? addresses[0] : from.remote.address),
                          "selected IP must correspond to the observed remote host");
                    now += 60000;
                    check((await from.addresses())?.join() === addresses.join(), "lost accepted snapshot with details inactive");
                    from.api.requestLANAddresses(1);
                    check(!channel(from).sent.length, "polled a completed interface report");
                }
                if (localType === "host" && remoteType === "prflx") {
                    // The mobile viewer selects a masked host and the Mac's srflx.
                    // The Mac sees the viewer at its mapped address and a different port.
                    Object.assign(a.remote, {candidateType:"srflx", address:"2400::cd", port:29999});
                    Object.assign(b.local, {candidateType:"host", address:undefined});
                    Object.assign(b.remote, {candidateType:"srflx", address:"2400:0:0:0:0:0:0:ab", port:28888});
                    await a.monitor(); await b.monitor();
                    async function observation(change = {}) {
                        now += 6000;
                        a.api.requestLANAddresses(1); deliver(a,b);
                        await reply(b,requests(b).at(-1).value);
                        const packet = JSON.parse(channel(b).sent.shift());
                        check(packet.observed?.ip === b.remote.address, "not the Mac's selected remote address");
                        if (change === null) delete packet.observed;
                        else Object.assign(packet.observed, change);
                        channel(a).onmessage({data:JSON.stringify(packet)});
                        return a.observedEndpoint();
                    }
                    for (const change of [null, {ip:"2400::dc"}, {port:28777}, {type:"relay"}, {username:"old"},
                                          {peerUsername:"old"}, {ip:"0.0.0.0"}, {ip:"ff02::1"}]) {
                        await a.changePair();
                        check(!(await observation(change)), "accepted invalid or uncorroborated peer observation");
                    }
                    await a.changePair();
                    const seen = await observation();
                    check(seen?.address === b.remote.address && seen.port === 28888 && seen.candidateType === "srflx",
                          "lost the viewer's peer-observed mapped socket");
                    const local = JSON.parse(await a.api.connectionStatistics(1)).localCandidate;
                    check(local.address === a.local.address && local.port === 5600, "mixed a mapped address and a host socket");
                    now += 6000;
                    const legacyID = crypto.randomUUID();
                    channel(b).onmessage({data:JSON.stringify({type:"request",id:legacyID})});
                    await reply(b,legacyID);
                    check(JSON.parse(channel(b).sent.shift()).observed === undefined, "unsolicited observation in a legacy reply");
                    function stillSeen(value, reason) {
                        check(value?.address === seen.address && value.port === seen.port && value.candidateType === seen.candidateType, reason);
                    }
                    now += 60000;
                    for (let i = 0; i < 20; i++) {
                        now += 1000;
                        stillSeen(await a.observedEndpoint(), "aged out the verified selected socket");
                        a.api.requestLANAddresses(1);
                    }
                    check(!channel(a).sent.length, "repeated requests for an already answered path");
                    // On cellular WebKit keeps selecting the same pair while running
                    // another check on it, alternating succeeded and in-progress.
                    const transport = {id:"transport", type:"transport", selectedCandidatePairId:a.pair.id};
                    a.report.set(transport.id, transport);
                    const connectedEvents = () => a.events.filter(event => event.event === "connected").length;
                    const beforeChecks = connectedEvents();
                    for (const iceState of ["connected", "completed"]) {
                        a.pc.iceConnectionState = iceState;
                        a.pair.state = "in-progress";
                        stillSeen(await a.observedEndpoint(), "lost the selected socket during a connectivity check");
                        await a.monitor();
                        a.api.requestLANAddresses(1);
                        stillSeen(await a.observedEndpoint(), "the monitor retired the selected pair during a connectivity check");
                        a.pair.state = "succeeded";
                        await a.monitor();
                    }
                    check(!channel(a).sent.length && connectedEvents() === beforeChecks, "rechecking caused a new exchange or reconnection");
                    a.pair.state = "in-progress";
                    delete transport.selectedCandidatePairId;
                    check(!(await a.observedEndpoint()), "trusted an in-progress pair without a transport selection");
                    transport.selectedCandidatePairId = a.pair.id;
                    a.pc.iceConnectionState = "disconnected";
                    check(!(await a.observedEndpoint()), "trusted an in-progress pair after ICE disconnected");
                    a.pc.iceConnectionState = "connected";
                    a.pair.state = "failed";
                    check(!(await a.observedEndpoint()), "trusted a failed pair");
                    a.pair.state = "in-progress";
                    check(!(await a.observedEndpoint()), "revived a failed pair on a connectivity check");
                    a.pair.state = "succeeded";
                    await a.monitor();
                    stillSeen(await observation(), "could not verify the selected socket after a new success");
                    a.pair.state = "in-progress";
                    a.remote.port++;
                    check(!(await a.observedEndpoint()), "trusted a changed socket based on an in-progress check");
                    a.remote.port--;
                    check(!(await a.observedEndpoint()), "restored a changed pair before a successful check");
                    a.pair.state = "succeeded";
                    a.report.delete(transport.id);
                    await a.monitor();
                    stillSeen(await observation(), "could not reverify the selected path");
                    // The background route monitor can get an incomplete WebKit snapshot
                    // between two complete detail reads, even while the ICE connection is up.
                    const completeStats = a.pc.getStats.bind(a.pc);
                    for (const incomplete of [() => new Map(), () => { throw Error("stats temporarily unavailable"); }]) {
                        a.pc.getStats = incomplete;
                        await a.monitor();
                        a.pc.getStats = completeStats;
                        stillSeen(await a.observedEndpoint(), "a detail read identified the verified path before the monitor recovered");
                        await a.monitor();
                        stillSeen(await a.observedEndpoint(), "an inconclusive monitor sample erased the same path's verified socket");
                        a.api.requestLANAddresses(1);
                        check(!channel(a).sent.length, "requested the same verified socket after an inconclusive monitor sample");
                    }
                    channel(a).onmessage({data:JSON.stringify({type:"response",id:crypto.randomUUID(),addresses:[]})});
                    stillSeen(await a.observedEndpoint(), "stale or unsolicited response displaced the observation");
                    const foundation = a.local.foundation;
                    delete a.local.foundation;
                    stillSeen(await a.observedEndpoint(), "missing optional stats displaced the observation");
                    a.local.foundation = foundation;
                    for (const desc of [a.pc.currentRemoteDescription, a.pc.currentLocalDescription]) {
                        const previous = desc.sdp;
                        desc.sdp = previous.replace("a=ice-ufrag:", "a=ice-ufrag:restart-");
                        check(!(await a.observedEndpoint()), "reported a socket across an ICE restart");
                        desc.sdp = previous;
                        check(!(await a.observedEndpoint()), "resurrected a socket after an ICE restart");
                        await a.monitor();
                        stillSeen(await observation(), "could not verify a new observation");
                    }
                    a.pc.getStats = () => new Map();
                    await a.monitor();
                    a.pc.getStats = completeStats;
                    a.remote.port++;
                    check(!(await a.observedEndpoint()), "kept observation after the selected path changed");
                    a.remote.port--;
                    check(!(await a.observedEndpoint()), "revived the previous socket after switching back");
                    await a.monitor();
                    stillSeen(await observation(), "could not reverify the current socket");
                    a.pc.getStats = () => new Map();
                    await a.monitor();
                    a.pc.getStats = completeStats;
                    a.pc.connectionState = "disconnected";
                    a.pc.onconnectionstatechange();
                    a.pc.connectionState = "connected";
                    await a.monitor();
                    check(!(await a.observedEndpoint()), "reused a socket after disconnecting");
                    stillSeen(await observation(), "did not exchange new evidence after reconnecting");
                    channel(a).close();
                    check(!(await a.observedEndpoint()), "kept a socket after the diagnostic channel closed");
                    a.api.close(2); b.api.close(2);
                    const retired = await a.api.connectionStatistics(1).then(() => false, () => true);
                    check(retired, "queried retired session after disposal");
                    return;
                }
                if (a.remote.candidateType === "host") {
                    // A NAT can preserve the port or change it. A peer's own host observation
                    // is useful in both cases, but it cannot identify our peer-reflexive destination.
                    const saved = {...a.remote};
                    for (const port of [b.local.port, b.local.port + 399]) {
                        Object.assign(a.remote, {candidateType:"prflx", address:undefined, port});
                        await a.monitor(); now += 6000;
                        a.api.requestLANAddresses(1); deliver(a,b);
                        await reply(b, requests(b).at(-1).value); deliver(b,a);
                        const peer = await a.ownerEndpoint();
                        check(peer?.address === addresses[0] && peer.port === b.local.port, "wrong peer-reported inside endpoint");
                        const observed = await a.endpoint();
                        check(!observed.address && observed.port === port && observed.candidateType === "prflx", "NAT port/host misattributed to remote path");
                    }
                    Object.assign(a.remote, saved); await a.monitor();
                    // WebKit may report only a numeric local IP to the owner and only the SDP alias to the viewer.
                    const alias = b.local.address;
                    b.local.address = addresses[0];
                    await b.monitor(); now += 6000;
                    a.api.requestLANAddresses(1); deliver(a,b);
                    const numericID = requests(b).at(-1).value;
                    check(await b.api.localLANSelection(1, {requestID:numericID}) === addresses[0], "lost numeric owner evidence");
                    await b.api.replyLANAddresses(1, {requestID:numericID, addresses:JSON.stringify(addresses)});
                    deliver(b,a);
                    check((await a.endpoint()).address === addresses[0], "did not correlate numeric owner stats with the signaled alias");
                    b.local.address = alias;
                    await b.monitor();
                    b.local.usernameFragment = "superseded";
                    await b.monitor(); await a.changePair(); now += 6000;
                    a.api.requestLANAddresses(1); deliver(a,b);
                    const retired = requests(b).at(-1).value;
                    check(await b.api.localLANSelection(1, {requestID:retired}) === "", "verified stats from retired ICE generation");
                    await reply(b,retired); deliver(b,a);
                    check(!(await a.ownerEndpoint()), "returned an old owner socket");
                    delete b.local.usernameFragment; await b.monitor();
                    const old = a.pc.currentRemoteDescription.sdp;
                    a.pc.currentRemoteDescription.sdp = old.replace("ice-ufrag:second", "ice-ufrag:restart");
                    check((await a.endpoint()).address === a.remote.address, "confused ICE generations");
                    a.pc.currentRemoteDescription.sdp = old;
                    for (const change of [{host:a.local.address}, {port:7777}, {username:"unknown"}, {peerUsername:"previous"}, {ip:"192.168.2.21"}]) {
                        await a.changePair(); now += 6000;
                        a.api.requestLANAddresses(1); deliver(a,b);
                        await reply(b, requests(b).at(-1).value);
                        const packet = JSON.parse(channel(b).sent.shift());
                        Object.assign(packet.selected, change);
                        channel(a).onmessage({data:JSON.stringify(packet)});
                        check((await a.endpoint()).address === a.remote.address, "promoted inconsistent owner observation");
                        if (change.username || change.peerUsername) check(!(await a.ownerEndpoint()), "reported another ICE generation's socket");
                    }
                    const oldLocal = b.pc.currentLocalDescription.sdp;
                    b.pc.currentLocalDescription.sdp = oldLocal.replace("ice-ufrag:second", "ice-ufrag:" + "a".repeat(256));
                    const many = Array.from({length:8}, (_, i) => "fd00:1234:1234:1234:1234:1234:1234:123" + i);
                    await b.monitor(); await a.changePair(); now += 6000;
                    a.api.requestLANAddresses(1); deliver(a,b);
                    await b.api.replyLANAddresses(1, {requestID:requests(b).at(-1).value, addresses:JSON.stringify(many),
                                                      selectedHost:b.local.address, selectedIP:many[0]});
                    const bounded = channel(b).sent.shift();
                    check(bounded.length <= 768 && !JSON.parse(bounded).selected, "oversized optional field could close older channels");
                    channel(a).onmessage({data:bounded});
                    check(channel(a).readyState === "open", "compatible reply closed the channel");
                    b.pc.currentLocalDescription.sdp = oldLocal; await b.monitor();
                }
                const previousType = a.remote.candidateType;
                a.remote.candidateType = previousType === "prflx" ? "host" : "prflx";
                check(await a.addresses() === undefined, "stale result after type changed with identical IDs and ports");
                await a.monitor();
                a.remote.candidateType = previousType;
                await a.monitor();
                check(await a.addresses() === undefined, "reused result after switching back");
                now += 16000;
                a.api.requestLANAddresses(1);
                const first = JSON.parse(channel(a).sent.shift());
                now += 9000;
                a.api.requestLANAddresses(1);
                check(!channel(a).sent.length, "retried before unanswered request timed out");
                now += 2000;
                a.api.requestLANAddresses(1);
                const retry = JSON.parse(channel(a).sent.shift());
                check(retry.id !== first.id, "retry reused its nonce");
                channel(a).onmessage({data:JSON.stringify({type:"response", id:first.id, addresses})});
                check(await a.addresses() === undefined, "used superseded reply");
                now += 60000;
                a.api.requestLANAddresses(1);
                check(!channel(a).sent.length, "polled a nonresponding peer indefinitely");
                await a.changePair();
                a.api.requestLANAddresses(1);
                const empty = JSON.parse(channel(a).sent.shift());
                channel(a).onmessage({data:JSON.stringify({type:"response", id:empty.id, addresses:[]})});
                now += 60000;
                check((await a.addresses())?.length === 0, "lost authoritative empty report");
                a.api.requestLANAddresses(1);
                check(!channel(a).sent.length, "retried an answered but empty report");
                await a.changePair();
                a.api.requestLANAddresses(1); deliver(a,b);
                const id = requests(b).at(-1).value;
                b.remote.port++;
                await reply(b,id);
                check(!channel(b).sent.length, "replied after candidate pair changed");
                b.remote.port--;
                for (const [type, protocol] of [["relay","udp"], ["unrecognized","udp"], [localType,"tcp"]]) {
                    b.remote.candidateType = type;
                    b.remote.protocol = protocol;
                    await reply(b,id);
                    check(!channel(b).sent.length, "disclosed on unsupported path: " + type + "/" + protocol);
                }
                b.remote.protocol = "udp";
                delete b.remote.candidateType;
                await b.monitor(); b.api.requestLANAddresses(1);
                check(!channel(b).sent.length && await b.addresses() === undefined, "used unidentified path");
                channel(a).onmessage({data:JSON.stringify({type:"response", id, addresses:["not an IP"]})});
                check(channel(a).readyState === "closed" && await a.addresses() === undefined, "accepted malformed list");
                a.api.close(2); b.api.close(2);
            }
            for (const mode of ["registered", "guestScreen"]) {
                await run(mode, "host", "host");
                await run(mode, "host", "prflx");
                await run(mode, "srflx", "prflx");
            }
            return "passed";
            } catch (error) { return String(error) + "\\n" + error.stack; }
            """, arguments: ["html": source], in: nil, contentWorld: .page)
        XCTAssertEqual(status as? String, "passed")
    }
}
