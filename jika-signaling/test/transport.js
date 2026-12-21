import { generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { once } from "node:events";
import { WebSocket } from "ws";
import { localWorker } from "./local-worker.js";
import { createSignalingServer } from "../src/node.js";

export const endpoint = "wss://signal.example.org/v1/signal";
export const keypair = () => {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  return { key: publicKey.export({ format: "jwk" }).x, privateKey };
};

// Opaque wire-shaped fixtures. Endpoints, not the server, authenticate the inner PLS1.
export const fixture = () => "PLS1." + randomBytes(320).toString("base64");

export function signed(pair, room, nonce, frame, url = endpoint) {
  const fields = frame.op === "listen" ? [frame.peers.join(",")] : [frame.key, frame.signal];
  if (frame.trickle === true) fields.push("trickle");
  const text = ["jika.signal.v1", url, room, nonce, frame.op, ...fields].join("\n");
  return { ...frame, signature: sign(null, Buffer.from(text), pair.privateKey).toString("base64url") };
}

function channel(ws) {
  const queue = [];
  let waiting;
  function put(value) {
    if (waiting) {
      const deliver = waiting;
      waiting = null;
      deliver(value);
    } else queue.push(value);
  }
  ws.addEventListener("message", e => put(JSON.parse(e.data)));
  ws.addEventListener("close", e => put({ close: e.code }));
  ws.addEventListener("error", () => put({ error: true }));
  return {
    ws, send: value => ws.send(JSON.stringify(value)),
    next: async () => {
      if (queue.length) return queue.shift();
      if (waiting) throw new Error("Concurrent receive");
      return new Promise((resolve, reject) => {
        const timeout = setTimeout(() => {
          waiting = null;
          reject(new Error("No response"));
        }, 4000);
        waiting = value => { clearTimeout(timeout); resolve(value); };
      });
    }
  };
}

export async function startTransport(t, transport, ids, issuer = "", extra = {}) {
  const env = { SIGNAL_URL: endpoint, JIKA_ROOMS: ids.join(","), JIKA_ISSUER: issuer, ...extra };
  const sockets = [];
  const remember = ws => {
    sockets.push(ws);
    return channel(ws);
  };
  if (transport === "node") {
    const server = createSignalingServer(env);
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    t.after(async () => {
      for (const ws of sockets) ws.terminate();
      await new Promise(resolve => server.close(resolve));
    });
    return (room, options = {}) => new Promise((resolve, reject) => {
      const ws = new WebSocket("ws://127.0.0.1:" + server.address().port + (options.path ?? "/v1/signal"), {
        headers: { Host: "signal.example.org", "X-JIKA-Room": room, ...options.headers }
      });
      const socket = remember(ws);
      ws.on("open", () => resolve(socket));
      ws.on("unexpected-response", (_req, res) => {
        res.resume();
        ws.terminate();
        resolve({ status: res.statusCode });
      });
      ws.on("error", reject);
    });
  }

  const mf = localWorker(env);
  t.after(async () => {
    for (const ws of sockets) if (ws.readyState === 1) ws.close();
    await mf.dispose();
  });
  await mf.ready;
  return async (room, options = {}) => {
    const res = await mf.dispatchFetch("https://signal.example.org" + (options.path ?? "/v1/signal"), {
      headers: { Upgrade: "websocket", "X-JIKA-Room": room, ...options.headers }
    });
    if (!res.webSocket) return { status: res.status };
    const socket = remember(res.webSocket);
    res.webSocket.accept();
    return socket;
  };
}
