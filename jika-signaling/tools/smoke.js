// Use only a dedicated test room. A successful listen supersedes its previous socket.
import { createPrivateKey, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { once } from "node:events";
import assert from "node:assert/strict";
import { WebSocket } from "ws";
import { settings, signedBytes, inviteBytes, MAX_FRAME, isKey } from "../src/protocol.js";
import { publicId } from "./keys.js";

const [, , url, file, mode] = process.argv;
if (!url || !file || (mode && mode !== "--trickle")) {
  throw new Error("Usage: node tools/smoke.js SIGNAL_URL TEST_KEY_FILE [--trickle]");
}
const trickle = mode === "--trickle";
const hostKey = createPrivateKey(readFileSync(file));
const room = publicId(hostKey);
settings({ SIGNAL_URL: url, JIKA_ROOMS: room });
const clientKey = generateKeyPairSync("ed25519").privateKey;
const peer = publicId(clientKey);
const headers = { "X-JIKA-Room": room };
if (trickle) headers["X-JIKA-Trickle"] = "1";
headers["X-JIKA-Invite"] = sign(null, inviteBytes(url, room), hostKey).toString("base64url");
if (process.env.JIKA_PASS) headers["X-JIKA-Pass"] = process.env.JIKA_PASS;
const sockets = [];
const abort = AbortSignal.timeout(15_000);

function next(ws, event = "message") {
  return once(ws, event, { signal: abort });
}

async function connect() {
  const ws = new WebSocket(url, { headers, maxPayload: MAX_FRAME, perMessageDeflate: false,
    followRedirects: false, handshakeTimeout: 8000 });
  sockets.push(ws);
  ws.on("error", () => {}); // Errors also reject next().
  const [data] = await next(ws);
  const { op, nonce, trickle: supported } = JSON.parse(data);
  assert.ok(op === "challenge" && isKey(nonce));
  if (trickle) assert.equal(supported, true, "The server did not advertise Trickle ICE");
  return { ws, nonce };
}

function prove(connection, key, frame) {
  if (trickle) frame.trickle = true;
  const signature = sign(null, signedBytes(url, room, connection.nonce, frame), key).toString("base64url");
  connection.ws.send(JSON.stringify({ ...frame, signature }));
}

try {
  const host = await connect();
  const ready = next(host.ws);
  prove(host, hostKey, { op: "listen", peers: [peer] });
  assert.equal(JSON.parse((await ready)[0]).op, "ready");
  const pong = next(host.ws, "pong");
  host.ws.ping();
  await pong;
  const caller = await connect();
  const offer = "PLS1." + randomBytes(512).toString("base64");
  const incoming = next(host.ws);
  prove(caller, clientKey, { op: "offer", key: peer, signal: offer });
  const request = JSON.parse((await incoming)[0]);
  assert.ok(request.op === "offer" && request.key === peer && request.id === caller.nonce && request.signal === offer);
  if (trickle) assert.equal(request.trickle, true);
  const ack = next(caller.ws);
  host.ws.send(JSON.stringify({ op: "ack", id: request.id }));
  assert.deepEqual(JSON.parse((await ack)[0]), { op: "ack", id: caller.nonce });
  const answer = "PLS1." + randomBytes(512).toString("base64");
  const received = next(caller.ws);
  const closing = next(caller.ws, "close");
  host.ws.send(JSON.stringify({ op: "answer", id: request.id, signal: answer }));
  const [message] = await received;
  const result = JSON.parse(message);
  assert.ok(result.op === "answer" && result.id === caller.nonce && result.signal === answer);
  if (trickle) {
    for (const [from, to] of [[caller, host], [host, caller]]) {
      const frame = { op: "ice", id: request.id, signal: "PLI1." + randomBytes(256).toString("base64") };
      const incoming = next(to.ws);
      from.ws.send(JSON.stringify(frame));
      assert.deepEqual(JSON.parse((await incoming)[0]), frame);
    }
    const ended = next(host.ws);
    caller.ws.close(1000);
    assert.deepEqual(JSON.parse((await ended)[0]), { op: "closed", id: request.id });
  }
  const [code] = await closing;
  if (!trickle) assert.equal(code, 1000);
  console.log("OK — signed listen, ping, offer, ack, answer" +
    (trickle ? ", bidirectional Trickle ICE" : "") + " and caller close (synthetic payloads)");
} finally {
  for (const socket of sockets) socket.terminate();
}
