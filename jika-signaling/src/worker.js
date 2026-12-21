import { DurableObject } from "cloudflare:workers";
import { admission, settings } from "./protocol.js";
import { Room } from "./room.js";

function deny(status) {
  const headers = { "Cache-Control": "no-store" };
  if (status === 429) headers["Retry-After"] = "60";
  return new Response(null, { status, headers });
}

export default {
  async fetch(request, env) {
    try {
      const config = settings(env);
      const url = new URL(request.url);
      if (url.protocol !== (config.loopback ? "http:" : "https:")) return deny(403);
      if (config.invitations) {
        // Bound signature checks and the creation of new rooms per source address.
        const ip = request.headers.get("CF-Connecting-IP");
        if (!ip || !env.SOURCES) return deny(403);
        if (!(await env.SOURCES.limit({ key: ip })).success) return deny(429);
      }
      const status = await admission(config, request.method, url.pathname + url.search,
        name => name === "host" ? url.host : request.headers.get(name));
      if (status !== 101) return deny(status);
      const room = request.headers.get("x-jika-room");
      if (!(await env.UPGRADES.limit({ key: room })).success) return deny(429);
      return await env.ROOMS.getByName(room).fetch(request);
    } catch {
      return deny(503);
    }
  }
};

export class SignalRoom extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.room = new Room(env.SIGNAL_URL, {
      all: () => ctx.getWebSockets(),
      get: ws => ws.deserializeAttachment(),
      set: (ws, state) => ws.serializeAttachment(state)
    });
  }

  async fetch(request) {
    const alarm = await this.ctx.storage.getAlarm();
    if (!this.room.canJoin()) return deny(429);
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server);
    const deadline = this.room.join(server, request.headers.get("x-jika-room"),
      request.headers.get("x-jika-trickle") === "1");
    // One coalesced cleanup alarm, never a recurring keepalive. Only the
    // timestamp is persisted. No pending HTTP response waits for an answer.
    if (alarm === null || alarm > deadline) await this.ctx.storage.setAlarm(deadline);
    return new Response(null, { status: 101, webSocket: client });
  }

  async alarm() {
    const next = this.room.expire();
    if (Number.isFinite(next)) await this.ctx.storage.setAlarm(next);
  }

  webSocketMessage(ws, data) {
    return this.room.message(ws, data);
  }

  webSocketClose(ws) {
    this.room.disconnected(ws);
    ws.close();
  }

  webSocketError(ws) {
    this.room.stop(ws, 4010);
  }
}
