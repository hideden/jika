import { createServer } from "node:http";
import { pathToFileURL } from "node:url";
import { WebSocketServer } from "ws";
import { admission, MAX_FRAME, settings } from "./protocol.js";
import { Room } from "./room.js";

function createRoom(url) {
  const active = new Set();
  const states = new WeakMap();
  const room = new Room(url, {
    all: () => Array.from(active),
    get: ws => states.get(ws),
    set: (ws, state) => states.set(ws, state)
  });
  return { room, active, start: Date.now(), count: 0 };
}

function reject(socket, code) {
  const retry = code === 429 ? "Retry-After: 60\r\n" : "";
  socket.end("HTTP/1.1 " + code + " Rejected\r\nConnection: close\r\nCache-Control: no-store\r\n" +
    retry + "Content-Length: 0\r\n\r\n");
}

export function createSignalingServer(env) {
  const config = settings(env);
  if (config.invitations) throw new Error("Use JIKA_ROOMS or JIKA_ISSUER for Node.js");
  const rooms = new Map();
  const wss = new WebSocketServer({ noServer: true, maxPayload: MAX_FRAME, perMessageDeflate: false });
  const server = createServer({ headersTimeout: 10_000, requestTimeout: 15_000 }, (req, res) => {
    res.writeHead(404, { "Cache-Control": "no-store" }).end();
  });
  server.on("upgrade", async (req, socket, head) => {
    socket.on("error", () => socket.destroy());
    const code = await admission(config, req.method, req.url, name => req.headers[name]);
    if (socket.destroyed) return;
    if (code !== 101) return reject(socket, code);
    const id = req.headers["x-jika-room"];
    if (!rooms.has(id)) rooms.set(id, createRoom(config.url));
    const entry = rooms.get(id);
    if (Date.now() - entry.start >= 60_000) {
      entry.start = Date.now();
      entry.count = 0;
    }
    if (++entry.count > 30 || !entry.room.canJoin()) return reject(socket, 429);

    wss.handleUpgrade(req, socket, head, ws => {
      const { active, room } = entry;
      active.add(ws);
      const deadline = room.join(ws, id, req.headers["x-jika-trickle"] === "1");
      let expiry;
      function expireWhenDue() {
        const remaining = deadline - Date.now();
        // Node timers can fire just before a wall-clock deadline.
        if (remaining > 0) expiry = setTimeout(expireWhenDue, remaining).unref();
        else room.expire();
      }
      expireWhenDue();
      // Raw idle TCP timeout is reset by the client's protocol-level ping.
      socket.setTimeout(180_000, () => ws.terminate());
      ws.on("message", (data, binary) => room.message(ws, binary ? null : data.toString("utf8")));
      ws.on("error", () => room.stop(ws, 4010));
      ws.on("close", () => {
        clearTimeout(expiry);
        room.disconnected(ws);
        active.delete(ws);
      });
    });
  });
  const sweep = setInterval(() => {
    for (const [id, entry] of rooms) {
      if (!entry.active.size && Date.now() - entry.start >= 60_000) rooms.delete(id);
    }
  }, 60_000);
  sweep.unref();
  server.on("close", () => {
    clearInterval(sweep);
    wss.close();
  });
  return server;
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const port = Number(process.env.PORT ?? "8787");
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("Invalid PORT");
  const server = createSignalingServer(process.env);
  // Terminate TLS at a trusted reverse proxy on this same machine.
  server.listen(port, "127.0.0.1", () => console.log("JIKA signaling on loopback port " + port));
}
