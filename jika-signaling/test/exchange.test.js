import test from "node:test";
import assert from "node:assert/strict";
import { startTransport, fixture, keypair, signed, endpoint } from "./transport.js";
import { issue } from "../tools/keys.js";
import { sign } from "node:crypto";

async function open(connect, room) {
  const ws = await connect(room);
  assert.equal(ws.status, undefined, "HTTP " + ws.status);
  const { op, nonce } = await ws.next();
  assert.equal(op, "challenge");
  assert.match(nonce, /^[\w-]{43}$/);
  return { ...ws, nonce };
}

async function listen(connect, mac, peers) {
  const ws = await open(connect, mac.key);
  ws.send(signed(mac, mac.key, ws.nonce, { op: "listen", peers: peers.map(peer => peer.key) }));
  assert.deepEqual(await ws.next(), { op: "ready" });
  return ws;
}

async function call(connect, mac, peer) {
  const ws = await open(connect, mac.key);
  const signal = fixture();
  ws.send(signed(peer, mac.key, ws.nonce, { op: "offer", key: peer.key, signal }));
  return { ...ws, signal };
}

test("cloudflare | self-service rooms require an invitation bound to the room and deployment", async t => {
  const host = keypair(), guest = keypair();
  const connect = await startTransport(t, "cloudflare", [], "", { JIKA_ADMISSION: "invitation" });
  function invited(key, url) {
    const input = Buffer.from(["jika.signal.invitation.v1", url, host.key].join("\n"));
    const proof = sign(null, input, key.privateKey).toString("base64url");
    return room => connect(room, { headers: { "X-JIKA-Invite": proof, "CF-Connecting-IP": "192.0.2.1" } });
  }
  const allowed = invited(host, endpoint);
  assert.equal((await connect(host.key)).status, 403);
  assert.equal((await invited(guest, endpoint)(host.key)).status, 403);
  assert.equal((await invited(host, "wss://dev.example.org/v1/signal")(host.key)).status, 403);
  assert.equal((await allowed(guest.key)).status, 403);
  const listener = await listen(allowed, host, [guest]);
  const sender = await call(allowed, host, guest);
  assert.equal((await listener.next()).id, sender.nonce);
  const response = { op: "answer", id: sender.nonce, signal: fixture() };
  listener.send(response);
  assert.deepEqual(await sender.next(), response);
  assert.deepEqual(await sender.next(), { close: 1000 });
});

for (const transport of ["node", "cloudflare"]) {
  test(transport + " | 64 allowed callers fit in the listener's socket state", async t => {
    const mac = keypair();
    const peers = Array.from({ length: 64 }, () => keypair());
    const connect = await startTransport(t, transport, [mac.key]);
    const host = await listen(connect, mac, peers);
    for (const peer of [peers[0], peers[63]]) {
      const caller = await call(connect, mac, peer);
      assert.equal((await host.next()).id, caller.nonce);
      const reply = { op: "answer", id: caller.nonce, signal: fixture() };
      host.send(reply);
      assert.deepEqual(await caller.next(), reply);
      assert.deepEqual(await caller.next(), { close: 1000 });
    }
    const over = await open(connect, mac.key);
    over.send(signed(mac, mac.key, over.nonce, {
      op: "listen", peers: [...peers.map(p => p.key), keypair().key]
    }));
    assert.deepEqual(await over.next(), { close: 4000 });
  });

  test(transport + " | open challenges count towards capacity only in their own room", async t => {
    const mac = keypair(), other = keypair();
    const connect = await startTransport(t, transport, [mac.key, other.key]);
    const host = await listen(connect, mac, []);
    for (let i = 0; i < 16; i++) await open(connect, mac.key);
    assert.equal((await connect(mac.key)).status, 429);
    await listen(connect, other, []);
    host.ws.close();
  });

  test(transport + " | issuer-only server", async t => {
    const admin = keypair(), mac = keypair(), peer = keypair();
    const connect = await startTransport(t, transport, [], admin.key);
    const withPass = pass => room => connect(room, { headers: { "X-Jika-Pass": pass } });
    const good = withPass(issue(admin.privateKey, endpoint, mac.key, 3));
    const otherURL = withPass(issue(admin.privateKey, "wss://other.example.org/v1/signal", mac.key, 3));
    const bogus = withPass(issue(peer.privateKey, endpoint, mac.key, 3));
    for (const attempt of [connect, otherURL, bogus]) assert.equal((await attempt(mac.key)).status, 403);
    assert.equal((await good(peer.key)).status, 403);
    const host = await listen(good, mac, [peer]);
    const caller = await call(good, mac, peer);
    assert.equal((await host.next()).id, caller.nonce);
    const response = { op: "answer", id: caller.nonce, signal: fixture() };
    host.send(response);
    assert.deepEqual(await caller.next(), response);
    assert.deepEqual(await caller.next(), { close: 1000 });
  });

  test(transport + " | a missing Mac never receives a queued offer or redirects it to another Mac", async t => {
    const macs = Array.from({ length: 3 }, keypair);
    const peer = keypair();
    const connect = await startTransport(t, transport, macs.map(mac => mac.key));
    // Use the very same caller at each host so only the chosen room determines the destination.
    const first = await listen(connect, macs[0], [peer]);
    const last = await listen(connect, macs[2], [peer]);
    const absent = await call(connect, macs[1], peer);
    assert.deepEqual(await absent.next(), { close: 4004 });
    const middle = await listen(connect, macs[1], [peer]);
    const unlisted = await call(connect, macs[1], keypair());
    assert.deepEqual(await unlisted.next(), { close: 4004 });

    const hosts = [first, middle, last];
    const calls = await Promise.all(macs.map(mac => call(connect, mac, peer)));
    for (const [index, host] of hosts.entries()) {
      const current = calls[index];
      // The first offer on each listener must be its own new request.
      assert.deepEqual(await host.next(), { op: "offer", id: current.nonce, key: peer.key, signal: current.signal });
      const reply = { op: "answer", id: current.nonce, signal: fixture() };
      host.send(reply);
      assert.deepEqual(await current.next(), reply);
      assert.deepEqual(await current.next(), { close: 1000 });
    }
  });

  test(transport + " | private rendezvous", { timeout: 40_000 }, async t => {
    const mac = keypair(), other = keypair(), a = keypair(), b = keypair();
    const connect = await startTransport(t, transport, [mac.key, other.key]);

    await t.test("admission rejects unknown rooms, URL parameters, browsers and the push API", async () => {
      assert.equal((await connect(a.key)).status, 403);
      assert.equal((await connect(mac.key, { path: "/push" })).status, 404);
      assert.equal((await connect(mac.key, { path: "/v1/signal?room=bad" })).status, 404);
      assert.equal((await connect(mac.key, { headers: { Origin: "https://example.org" } })).status, 403);
    });
    const host = await listen(connect, mac, [a, b]);
    await t.test("caller signature binds the fresh challenge, endpoint and exact offer", async () => {
      for (const variation of ["challenge", "endpoint", "offer"]) {
        const ws = await open(connect, mac.key);
        const proof = signed(a, mac.key, variation === "challenge" ? host.nonce : ws.nonce,
          { op: "offer", key: a.key, signal: fixture() },
          variation === "endpoint" ? "wss://other.example.org/v1/signal" : endpoint);
        if (variation === "offer") proof.signal = fixture();
        ws.send(proof);
        assert.deepEqual(await ws.next(), { close: 4003 });
      }
    });
    await t.test("no message, terminal, raw SDP, extra fields or stream is accepted", async () => {
      for (const frame of [
        { op: "message", data: "body" }, { op: "terminal", data: "body" },
        { op: "offer", key: a.key, signal: "v=0", signature: "" },
        { op: "offer", key: a.key, signal: fixture(), signature: "", extra: "not allowed" }
      ]) {
        const ws = await open(connect, mac.key);
        ws.send(frame);
        assert.deepEqual(await ws.next(), { close: 4000 });
      }
      const ws = await call(connect, mac, a);
      assert.equal((await host.next()).id, ws.nonce);
      ws.send(signed(a, mac.key, ws.nonce, { op: "offer", key: a.key, signal: fixture() }));
      assert.deepEqual(await ws.next(), { close: 4000 });
    });
    await t.test("only the named host sees the offer, only its caller receives the answer", async () => {
      const alt = await listen(connect, other, [a]);
      const one = await call(connect, mac, a);
      const two = await call(connect, mac, b);
      const three = await call(connect, other, a);
      const requests = [await host.next(), await host.next()];
      const answer = fixture();
      for (const [caller, key, listener] of [[two, b.key, host], [three, a.key, alt], [one, a.key, host]]) {
        const offer = listener === alt ? await alt.next() : requests.find(value => value.id === caller.nonce);
        assert.deepEqual(offer, { op: "offer", key, signal: caller.signal, id: caller.nonce });
        const ack = { op: "ack", id: caller.nonce };
        listener.send(ack);
        listener.send(ack);
        assert.deepEqual(await caller.next(), ack);
        const response = { op: "answer", id: caller.nonce, signal: answer };
        listener.send(response);
        assert.deepEqual(await caller.next(), response);
        assert.deepEqual(await caller.next(), { close: 1000 });
        listener.send(response);
      }
      alt.ws.close();
    });
    await t.test("offline and unauthorized callers cannot queue an offer", async () => {
      assert.deepEqual(await (await call(connect, mac, keypair())).next(), { close: 4004 });
      assert.deepEqual(await (await call(connect, other, a)).next(), { close: 4004 });
    });
    await t.test("an invalid listener cannot replace the Mac", async () => {
      const ws = await open(connect, mac.key);
      ws.send(signed(a, mac.key, ws.nonce, { op: "listen", peers: [] }));
      assert.deepEqual(await ws.next(), { close: 4003 });
      const live = await call(connect, mac, a);
      assert.equal((await host.next()).id, live.nonce);
      live.ws.close();
    });
    await t.test("a listener replacement revokes old access and pending callers", async () => {
      const caller = await call(connect, mac, a);
      assert.equal((await host.next()).id, caller.nonce);
      const fresh = await listen(connect, mac, [b]);
      assert.deepEqual(await host.next(), { close: 4009 });
      assert.deepEqual(await caller.next(), { close: 4004 });
      assert.deepEqual(await (await call(connect, mac, a)).next(), { close: 4004 });
      const current = await call(connect, mac, b);
      assert.equal((await fresh.next()).id, current.nonce);
      fresh.ws.close();
      assert.deepEqual(await current.next(), { close: 4004 });
    });
  });
}

// Use the same room, keys, URL, relay and WebSocket for both versions.
async function trickleSocket(connect, room) {
  const channel = await connect(room, { headers: { "X-JIKA-Trickle": "1" } });
  const { op, nonce, trickle } = await channel.next();
  assert.equal(op, "challenge");
  assert.equal(trickle, true);
  return { ...channel, nonce };
}

for (const transport of ["node", "cloudflare"]) {
  test(transport + " | incremental encrypted candidates stay bound to the original caller", async t => {
    const host = keypair(), peer = keypair();
    const connect = await startTransport(t, transport, [host.key]);
    const receiver = await trickleSocket(connect, host.key);
    receiver.send(signed(host, host.key, receiver.nonce, {op:"listen", peers:[peer.key], trickle:true}));
    assert.equal((await receiver.next()).op, "ready");
    const client = await trickleSocket(connect, host.key);
    const other = await trickleSocket(connect, host.key);
    for (const caller of [client, other]) {
      caller.send(signed(peer, host.key, caller.nonce, {op:"offer", key:peer.key, signal:fixture(), trickle:true}));
      const offer = await receiver.next();
      assert.equal(offer.trickle, true);
      assert.equal(offer.id, caller.nonce);
      receiver.send({op:"ack", id:offer.id});
      receiver.send({op:"answer", id:offer.id, signal:fixture()});
      assert.equal((await caller.next()).op, "ack");
      assert.equal((await caller.next()).op, "answer");
    }
    const ice = () => ({op:"ice", id:client.nonce, signal:fixture().replace("PLS1.", "PLI1.")});
    const one = ice(), two = ice();
    client.send(one);
    client.send(two);
    assert.deepEqual(await receiver.next(), one);
    assert.deepEqual(await receiver.next(), two);
    receiver.send(two);
    assert.deepEqual(await client.next(), two);
    other.send(one);
    assert.deepEqual(await other.next(), {close:4000});
    assert.deepEqual(await receiver.next(), {op:"closed",id:other.nonce});
    for (let i=2; i<16; i++) {
      client.send(one);
      assert.deepEqual(await receiver.next(),one);
    }
    client.send(one);
    assert.deepEqual(await client.next(), {close:4029});
    assert.deepEqual(await receiver.next(), {op:"closed",id:client.nonce});
    // A v1 caller still gets a single answer and close from this same host.
    const legacy = await call(connect, host, peer);
    assert.equal((await receiver.next()).trickle, undefined);
    receiver.send({op:"answer", id:legacy.nonce, signal:fixture()});
    assert.equal((await legacy.next()).op, "answer");
    assert.deepEqual(await legacy.next(), {close:1000});
  });

  test(transport + " | verified callers fall back before forwarding a partial offer to a v1 host", async t => {
    const host = keypair(), peer = keypair();
    const connect = await startTransport(t, transport, [host.key]);
    const receiver = await listen(connect, host, [peer]);
    const client = await trickleSocket(connect, host.key);
    client.send(signed(peer, host.key, client.nonce, {op:"offer", key:peer.key, signal:fixture(), trickle:true}));
    const challenge = await client.next();
    assert.equal(challenge.op, "legacy");
    assert.equal(challenge.id, client.nonce);
    assert.notEqual(challenge.nonce, client.nonce);
    const full = fixture();
    client.send(signed(peer, host.key, challenge.nonce, {op:"offer", key:peer.key, signal:full}));
    assert.deepEqual(await receiver.next(), {op:"offer", id:challenge.nonce, key:peer.key, signal:full});
    receiver.send({op:"answer", id:challenge.nonce, signal:fixture()});
    assert.equal((await client.next()).op, "answer");
    assert.deepEqual(await client.next(), {close:1000});
    const invalid = await trickleSocket(connect,host.key);
    const frame = signed(peer, host.key, invalid.nonce, {op:"offer", key:peer.key, signal:fixture()});
    invalid.send({...frame,trickle:true});
    assert.deepEqual(await invalid.next(), {close:4003});
  });
}
