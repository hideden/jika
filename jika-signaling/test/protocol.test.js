import test from "node:test";
import assert from "node:assert/strict";
import { sign } from "node:crypto";
import { admission, EXCHANGE_MS, MAX_CLIENTS, MAX_FRAME, MAX_SIGNAL, readFrame, settings } from "../src/protocol.js";
import { Room } from "../src/room.js";
import { estimate } from "../tools/cost.js";
import { endpoint, fixture, keypair, signed } from "./transport.js";

test("unconfigured installations, noncanonical public endpoints and wildcards fail closed", () => {
  const room = keypair().key;
  for (const SIGNAL_URL of ["ws://example.org/v1/signal", "wss://user@example.org/v1/signal",
    "wss://example.org/v1/signal?query", "wss://example.org/v1/signal#", "wss://example.org/v2/signal",
    "wss://example.org/v1/signal/", "wss://example.org:443/v1/signal"]) {
    assert.throws(() => settings({ SIGNAL_URL, JIKA_ROOMS: room }));
  }
  for (const JIKA_ROOMS of ["", "*", room + ",", room + ",malformed"]) {
    assert.throws(() => settings({ SIGNAL_URL: endpoint, JIKA_ROOMS }));
  }
  assert.ok(settings({ SIGNAL_URL: "ws://127.0.0.1:8787/v1/signal", JIKA_ROOMS: room }).loopback);
});

test("an authentic expired pass fails before a socket is created", async () => {
  const admin = keypair(), room = keypair().key;
  const expiry = Math.floor(Date.now() / 1000) - 1;
  const bytes = Buffer.from(["jika.signal.admission.v1", endpoint, room, expiry].join("\n"));
  const pass = expiry + "." + sign(null, bytes, admin.privateKey).toString("base64url");
  const config = settings({ SIGNAL_URL: endpoint, JIKA_ISSUER: admin.key });
  const headers = { host: "signal.example.org", "x-jika-room": room, "x-jika-pass": pass, upgrade: "websocket" };
  assert.equal(await admission(config, "GET", "/v1/signal", name => headers[name]), 403);
});

test("wire budget enforces canonical PLS1 and one bounded message", () => {
  const id = keypair().key;
  for (const signal of ["", "PLS1.bm8=", fixture().slice(0, -1), fixture() + "\n",
    "PLS1." + "A".repeat(MAX_SIGNAL)]) {
    assert.throws(() => readFrame(JSON.stringify({ op: "answer", id, signal })));
  }
  assert.throws(() => readFrame(" ".repeat(MAX_FRAME + 1)));
  assert.throws(() => readFrame(new Uint8Array(1)));
  assert.throws(() => readFrame("null"));
  assert.throws(() => readFrame(JSON.stringify({ op: "listen", peers: [id, id], signature: "" })));
  const signal = "PLS1." + "A".repeat(MAX_SIGNAL - 8);
  assert.equal(readFrame(JSON.stringify({ op: "answer", id, signal })).signal, signal);
});

function arena(record = () => {}) {
  let now = 100_000;
  const sockets = new Map();
  const store = {
    all: () => [...sockets.keys()],
    get: ws => structuredClone(sockets.get(ws)),
    set: (ws, state) => {
      record(structuredClone(state));
      sockets.set(ws, structuredClone(state));
    }
  };
  const restore = () => new Room(endpoint, store, () => now);
  function connect(room, trickle = false) {
    const ws = { readyState: 1, messages: [],
      send(raw) { this.messages.push(JSON.parse(raw)); },
      close(code) { this.readyState = 3; this.code = code; } };
    restore().join(ws, room, trickle);
    ws.nonce = ws.messages.shift().nonce;
    return ws;
  }
  return { restore, connect, advance: ms => { now += ms; }, states: () => JSON.stringify([...sockets.values()]) };
}

test("a completed exchange never writes either payload or a call history to socket state", async () => {
  const writes = [];
  const { restore, connect, states } = arena(state => writes.push(state));
  const mac = keypair(), peer = keypair();
  const host = connect(mac.key);
  const listen = signed(mac, mac.key, host.nonce, { op: "listen", peers: [peer.key] });
  await restore().message(host, JSON.stringify(listen));
  assert.deepEqual(host.messages.shift(), { op: "ready" });
  const caller = connect(mac.key);
  const offer = signed(peer, mac.key, caller.nonce, { op: "offer", signal: fixture(), key: peer.key });
  await restore().message(caller, JSON.stringify(offer));
  assert.equal(host.messages.shift().signal, offer.signal);
  const ack = { op: "ack", id: caller.nonce };
  await restore().message(host, JSON.stringify(ack));
  assert.deepEqual(caller.messages.shift(), ack);
  const answer = { op: "answer", id: caller.nonce, signal: fixture() };
  await restore().message(host, JSON.stringify(answer));
  assert.deepEqual(caller.messages.shift(), answer);
  assert.equal(caller.code, 1000);

  // Inspect every write, including those overwritten before an object hibernates.
  const history = JSON.stringify(writes);
  for (const field of [offer.signal, answer.signal, offer.signature, listen.signature]) {
    assert.equal(history.includes(field), false);
  }
  const [listener, finished] = JSON.parse(states());
  assert.deepEqual(finished, { role: "closed" });
  assert.deepEqual(Object.keys(listener).sort(), ["count", "nonce", "peers", "role", "window"]);
  assert.equal(states().includes(caller.nonce), false);
  restore().disconnected(host);
  assert.deepEqual(JSON.parse(states()), [{ role: "closed" }, { role: "closed" }]);
});

test("expired calls cannot get an answer even if a cleanup alarm is delayed", async () => {
  const { restore, connect, advance, states } = arena();
  const mac = keypair(), peer = keypair();
  const host = connect(mac.key);
  const listen = signed(mac, mac.key, host.nonce, { op: "listen", peers: [peer.key] });
  await restore().message(host, JSON.stringify(listen));
  assert.deepEqual(host.messages.shift(), { op: "ready" });
  const caller = connect(mac.key);
  const input = signed(peer, mac.key, caller.nonce, { op: "offer", signal: fixture(), key: peer.key });
  await restore().message(caller, JSON.stringify(input));
  assert.equal(host.messages.shift().signal, input.signal);
  assert.equal(states().includes("PLS1."), false);
  assert.equal(states().includes(input.signature), false);
  advance(EXCHANGE_MS);
  await restore().message(host, JSON.stringify({ op: "answer", signal: fixture(), id: caller.nonce }));
  assert.deepEqual(caller.messages, [{ op: "expired" }]);
  assert.equal(caller.code, 4008);
  assert.equal(restore().expire(), Infinity);
  assert.equal(host.readyState, 1);
});

test("pre-auth capacity is bounded and a delayed first message cannot claim a host", async () => {
  const { restore, connect, advance } = arena();
  const mac = keypair();
  const sockets = Array.from({ length: MAX_CLIENTS }, () => connect(mac.key));
  assert.equal(restore().canJoin(), false);
  advance(EXCHANGE_MS);
  const ws = sockets[0];
  const frame = signed(mac, mac.key, ws.nonce, { op: "listen", peers: [] });
  await restore().message(ws, JSON.stringify(frame));
  assert.deepEqual(ws.messages, [{ op: "expired" }]);
  assert.equal(restore().canJoin(), true);
  assert.ok(sockets.every(socket => socket.code === 4008));
});

test("two simultaneous first messages cannot both consume the challenge", async () => {
  const { restore, connect } = arena();
  const mac = keypair(), ws = connect(mac.key);
  const raw = JSON.stringify(signed(mac, mac.key, ws.nonce, { op: "listen", peers: [] }));
  await Promise.all([restore().message(ws, raw), restore().message(ws, raw)]);
  assert.equal(ws.code, 4000);
  assert.deepEqual(ws.messages, []);
});

test("estimates include the Worker, DO messages, alarms, time and billing-unit rounding", () => {
  const normal = estimate({ hosts: 10_000 });
  assert.equal(normal.upgrades, 2_700_000);
  assert.equal(normal.doRequests, 5_685_000);
  assert.equal(normal.durationGBs, 8832);
  assert.equal(normal.usd.withPaidPlan, 5.75);
  assert.equal(estimate({ hosts: 1000 }).usd.overage, 0);
  assert.equal(estimate({ hosts: 10_000, listens: 24 }).usd.withPaidPlan, 7.55);
  assert.equal(estimate({ hosts: 100_000 }).usd.withPaidPlan, 18.50);
  assert.equal(estimate({ hosts: 100_000, activeMs: 30 }).usd.duration, 12.50);
  const trickle = estimate({ hosts: 10_000, updates: 4 });
  assert.equal(trickle.upgrades, normal.upgrades);
  assert.equal(trickle.inbound - normal.inbound, 6_000_000);
  assert.equal(trickle.doRequests, 5_985_000);
  assert.equal(trickle.durationGBs, 12672);
  assert.equal(trickle.usd.withPaidPlan, 5.75);
  assert.throws(() => estimate({ hosts: 1, calls: -1 }));
  assert.throws(() => estimate({ hosts: 1, updates: -1 }));
});
test("Trickle ICE survives hibernation, retains no content, obeys the original deadline", async () => {
  const states = [];
  const { restore, connect, advance } = arena(state => states.push(state));
  const host = keypair(), peer = keypair();
  const a = connect(host.key, true), b = connect(host.key, true);
  const send = (socket, frame) => restore().message(socket, JSON.stringify(frame));
  await send(a, signed(host, host.key, a.nonce, { op:"listen", peers:[peer.key], trickle:true }));
  assert.equal(a.messages.shift().op, "ready");
  const offer = signed(peer, host.key, b.nonce, { op:"offer", signal:fixture(), key:peer.key, trickle:true });
  await send(b, offer);
  assert.equal(a.messages.shift().signal, offer.signal);
  const answer = {op:"answer", id:b.nonce, signal:fixture()};
  await send(a, answer);
  assert.equal(b.messages.shift().signal, answer.signal);
  const ice = {op:"ice", id:b.nonce, signal:fixture().replace("PLS1.", "PLI1.")};
  await send(a, ice);
  assert.deepEqual(b.messages.shift(), ice);
  await send(b, ice);
  assert.deepEqual(a.messages.shift(), ice);
  for (const payload of [offer.signal, offer.signature, answer.signal, ice.signal]) {
    assert.equal(JSON.stringify(states).includes(payload), false);
  }
  advance(30001);
  await send(b, ice);
  assert.equal(b.code, 4008);
  assert.deepEqual(a.messages, [{op:"closed",id:b.nonce}]);
  assert.throws(() => readFrame(JSON.stringify({...ice, signal:offer.signal})));
  assert.throws(() => readFrame(JSON.stringify({...ice, signal:"PLI1." + "A".repeat(8192)})));
  assert.throws(() => readFrame(JSON.stringify({...ice, address:"192.0.2.1"})));
});
