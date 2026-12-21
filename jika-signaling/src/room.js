import { base64url, EXCHANGE_MS, MAX_CLIENTS, readFrame, verify } from "./protocol.js";

function send(ws, payload) {
  try {
    if (ws.readyState !== 1) return false;
    ws.send(JSON.stringify(payload));
    return true;
  } catch { return false; }
}

function close(ws, code) {
  try { ws.close(code); } catch { /* Lost connection */ }
}

// One instance per host key. All durable state travels with the sockets.
// Neither the offer nor the answer is retained in an attachment.
export class Room {
  constructor(url, sockets, now = Date.now) {
    this.url = url;
    this.sockets = sockets;
    this.now = now;
  }

  active() {
    return this.sockets.all().filter(ws => ws.readyState === 1 && this.sockets.get(ws)?.role !== "closed");
  }

  canJoin() {
    this.expire();
    return this.active().filter(ws => this.sockets.get(ws)?.role !== "host").length < MAX_CLIENTS;
  }

  join(ws, room, trickle = false) {
    const nonce = base64url(crypto.getRandomValues(new Uint8Array(32)));
    const deadline = this.now() + EXCHANGE_MS;
    this.sockets.set(ws, { role: "new", room, nonce, deadline, trickle });
    if (!send(ws, { op: "challenge", nonce, ...(trickle && { trickle: true }) })) this.stop(ws, 4010);
    return deadline;
  }

  stop(ws, code) {
    // Proxies can deliver the final Close late, particularly on sockets
    // that never sent a single frame. Give the client a terminal event too.
    if (code === 4008) send(ws, { op: "expired" });
    this.disconnected(ws);
    close(ws, code);
  }

  disconnected(ws) {
    const state = this.sockets.get(ws);
    if (!state || state.role === "closed") return;
    this.sockets.set(ws, { role: "closed" });
    if (state.role === "caller" && state.trickle) {
      const host = this.active().find(s => this.sockets.get(s).nonce === state.host);
      if (host) send(host, { op: "closed", id: state.nonce });
    }
    if (state.role !== "host") return;
    for (const socket of this.active()) {
      const entry = this.sockets.get(socket);
      if (entry.role === "caller" && entry.host === state.nonce) this.stop(socket, 4004);
    }
  }

  expire() {
    let next = Infinity;
    const now = this.now();
    for (const ws of this.active()) {
      const { deadline } = this.sockets.get(ws);
      if (deadline === undefined) continue;
      if (now >= deadline) this.stop(ws, 4008);
      else next = Math.min(next, deadline);
    }
    return next;
  }

  async message(ws, raw) {
    try {
      const state = this.sockets.get(ws);
      if (!state || state.role === "closed" || ws.readyState !== 1) return;
      if (state.deadline <= this.now()) return this.stop(ws, 4008);
      const frame = readFrame(raw);
      if (state.role === "host") return this.reply(ws, state, frame);
      if (state.role === "caller") {
        if (frame.op !== "ice" || !state.trickle || !state.answered || state.nonce !== frame.id) {
          return this.stop(ws, 4000);
        }
        const host = this.active().find(s => this.sockets.get(s).nonce === state.host);
        if (!host) return this.stop(ws, 4004);
        return this.candidate(ws, host, state, frame, "up");
      }
      if (state.role !== "new" || (frame.trickle && !state.trickle) || !["listen", "offer"].includes(frame.op)) return this.stop(ws, 4000);

      // Consume the challenge before yielding. A second frame cannot race verification.
      this.sockets.set(ws, { ...state, role: "verifying" });
      if (!await verify(this.url, state.room, state.nonce, frame)) return this.stop(ws, 4003);
      if (this.sockets.get(ws)?.role !== "verifying" || ws.readyState !== 1) return;
      if (state.deadline <= this.now()) return this.stop(ws, 4008);
      if (frame.op === "listen") {
        if (frame.peers.includes(state.room)) return this.stop(ws, 4003);
        // Replace the old socket only after a fresh proof of possession.
        for (const old of this.active()) {
          if (this.sockets.get(old).role === "host") this.stop(old, 4009);
        }
        this.sockets.set(ws, { role: "host", nonce: state.nonce, peers: frame.peers,
          window: this.now(), count: 0, ...(frame.trickle && { trickle: true }) });
        if (!send(ws, { op: "ready" })) this.stop(ws, 4010);
        return;
      }

      const host = this.active().find(socket => this.sockets.get(socket).role === "host");
      const listener = host && this.sockets.get(host);
      // Identical failure for an absent host and a key not on its current list.
      if (!listener?.peers.includes(frame.key)) return this.stop(ws, 4004);
      if (frame.trickle && !listener.trickle) {
        // A legacy receiver must never see a partial Offer. Issue a new, single-use
        // challenge to this verified caller without extending the initial deadline.
        const nonce = base64url(crypto.getRandomValues(new Uint8Array(32)));
        this.sockets.set(ws, { ...state, nonce, trickle: false });
        if (!send(ws, { op: "legacy", nonce, id: state.nonce })) this.stop(ws, 4010);
        return;
      }
      this.sockets.set(ws, { role: "caller", nonce: state.nonce, host: listener.nonce,
        trickle: frame.trickle === true, answered: false,
        deadline: state.deadline, ack: false });
      if (!send(host, { op: "offer", id: state.nonce, key: frame.key, signal: frame.signal,
          ...(frame.trickle && { trickle: true }) })) {
        this.stop(host, 4010);
      }
    } catch {
      this.stop(ws, 4000);
    }
  }

  candidate(caller, recipient, exchange, frame, direction) {
    // Only counters live in the hibernation attachment. No payloads, no queue.
    const count = (exchange[direction] ?? 0) + 1;
    const bytes = (exchange[direction + "Bytes"] ?? 0) + frame.signal.length;
    if (count > 16 || bytes > 65536) return this.stop(caller, 4029);
    this.sockets.set(caller, { ...exchange, [direction]: count, [direction + "Bytes"]: bytes });
    if (!send(recipient, frame)) this.stop(caller, 4010);
  }

  reply(ws, state, frame) {
    if (frame.op !== "ack" && frame.op !== "answer" && frame.op !== "ice") return this.stop(ws, 4000);
    if (this.now() - state.window >= 60_000) {
      state.window = this.now();
      state.count = 0;
      delete state.updates;
    }
    if (frame.op === "ice") {
      if (!state.trickle) return this.stop(ws, 4000);
      state.updates = (state.updates ?? 0) + 1;
      if (state.updates > 480) return this.stop(ws, 4029);
    } else if (++state.count > 120) return this.stop(ws, 4029);
    this.sockets.set(ws, state);
    const caller = this.active().find(socket => {
      const entry = this.sockets.get(socket);
      return entry.role === "caller" && entry.host === state.nonce && entry.nonce === frame.id;
    });
    // A reply that crossed a cancellation must not take down the listener.
    if (!caller) return;
    const exchange = this.sockets.get(caller);
    if (exchange.deadline <= this.now()) return this.stop(caller, 4008);
    if (frame.op === "ice") {
      if (!exchange.trickle || !exchange.answered) return this.stop(caller, 4000);
      return this.candidate(caller, caller, exchange, frame, "down");
    }
    if (exchange.answered) return this.stop(caller, 4000);
    if (frame.op === "ack") {
      if (exchange.ack) return;
      this.sockets.set(caller, { ...exchange, ack: true });
      if (!send(caller, { op: "ack", id: frame.id })) this.stop(caller, 4010);
      return;
    }
    const sent = send(caller, { op: "answer", id: frame.id, signal: frame.signal });
    if (sent && exchange.trickle) this.sockets.set(caller, { ...exchange, answered: true });
    else this.stop(caller, sent ? 1000 : 4010);
  }
}
