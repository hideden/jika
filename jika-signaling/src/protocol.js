export const PATH = "/v1/signal";
export const MAX_SIGNAL = 16 * 1024;
export const MAX_FRAME = MAX_SIGNAL + 1024;
export const EXCHANGE_MS = 30_000;
export const MAX_CLIENTS = 16;
const utf8 = new TextEncoder();

export function base64url(bytes) {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

export function decode(value, size) {
  if (typeof value !== "string" || value.length !== Math.ceil(size * 4 / 3) ||
      !/^[A-Za-z0-9_-]+$/.test(value)) throw new Error("encoding");
  const data = Uint8Array.from(atob(value.replaceAll("-", "+").replaceAll("_", "/")), c => c.charCodeAt(0));
  if (data.length !== size || base64url(data) !== value) throw new Error("encoding");
  return data;
}

export function isKey(value) {
  try { decode(value, 32); return true; } catch { return false; }
}

export function settings(env) {
  // No default public service, room discovery or wildcard admission.
  const url = new URL(env.SIGNAL_URL);
  const loopback = url.protocol === "ws:" && url.hostname === "127.0.0.1";
  if ((!loopback && url.protocol !== "wss:") || url.username || url.password ||
      url.pathname !== PATH || url.href !== env.SIGNAL_URL || url.href !== url.origin + PATH) {
    throw new Error("Invalid SIGNAL_URL");
  }
  const rooms = new Set(env.JIKA_ROOMS ? env.JIKA_ROOMS.split(",").map(key => key.trim()) : []);
  const issuer = env.JIKA_ISSUER || "";
  const invitations = env.JIKA_ADMISSION === "invitation";
  if (env.JIKA_ADMISSION && !invitations) throw new Error("Invalid JIKA_ADMISSION");
  if (invitations && (issuer || rooms.size)) throw new Error("Choose one admission mode");
  if ((!invitations && !issuer && !rooms.size) || (issuer && !isKey(issuer)) || ![...rooms].every(isKey)) {
    throw new Error("Set JIKA_ROOMS or JIKA_ISSUER to valid public keys");
  }
  return { url: url.href, host: url.host, loopback, rooms, issuer, invitations };
}

export function inviteBytes(url, room) {
  return utf8.encode(["jika.signal.invitation.v1", url, room].join("\n"));
}

export function passBytes(url, room, expiry) {
  return utf8.encode(["jika.signal.admission.v1", url, room, expiry].join("\n"));
}

// A pass lets an operator provision many rooms without a server-side user
// directory. It grants admission only. Both parties still prove their keys.
export async function admission(settings, method, path, header) {
  if (path !== PATH || method !== "GET") return 404;
  if (header("upgrade")?.toLowerCase() !== "websocket") return 426;
  const room = header("x-jika-room");
  if (header("host") !== settings.host || header("origin") != null ||
      header("sec-websocket-protocol") != null || !isKey(room)) return 403;
  if (settings.rooms.has(room)) return 101;
  // Explicitly opt in to self-service rooms. Their owner signs one server-specific
  // capability. Paired JIKA devices can derive it independently. This is not proof of an Apple or JIKA account.
  if (settings.invitations) {
    try {
      const proof = decode(header("x-jika-invite"), 64);
      const key = await crypto.subtle.importKey("raw", decode(room, 32), "Ed25519", false, ["verify"]);
      return await crypto.subtle.verify("Ed25519", key, proof, inviteBytes(settings.url, room)) ? 101 : 403;
    } catch { return 403; }
  }
  if (!settings.issuer) return 403;
  const pass = /^(\d{10})\.([-_A-Za-z0-9]{86})$/.exec(header("x-jika-pass") ?? "");
  if (!pass || Number(pass[1]) <= Math.floor(Date.now() / 1000)) return 403;
  try {
    const key = await crypto.subtle.importKey("raw", decode(settings.issuer, 32), "Ed25519", false, ["verify"]);
    const valid = await crypto.subtle.verify("Ed25519", key, decode(pass[2], 64), passBytes(settings.url, room, pass[1]));
    return valid ? 101 : 403;
  } catch { return 403; }
}

// These are dedicated routing keys. PLS1 and the pairing keys stay inside JIKA.
export function signedBytes(url, room, nonce, frame) {
  const lines = ["jika.signal.v1", url, room, nonce, frame.op];
  if (frame.op === "listen") lines.push(frame.peers.join(","));
  else if (frame.op === "offer") lines.push(frame.key, frame.signal);
  else throw new Error("operation");
  if (frame.trickle === true) lines.push("trickle");
  return utf8.encode(lines.join("\n"));
}

export async function verify(url, room, nonce, frame) {
  const raw = decode(frame.op === "listen" ? room : frame.key, 32);
  const publicKey = await crypto.subtle.importKey("raw", raw, "Ed25519", false, ["verify"]);
  return crypto.subtle.verify("Ed25519", publicKey, decode(frame.signature, 64),
    signedBytes(url, room, nonce, frame));
}

function signal(value, ice = false) {
  if (typeof value !== "string" || value.length > (ice ? 8192 : MAX_SIGNAL) ||
      !value.startsWith(ice ? "PLI1." : "PLS1.") || !/^[A-Za-z0-9+/]+={0,2}$/.test(value.slice(5))) return false;
  const wire = atob(value.slice(5));
  return wire.length > 112 && btoa(wire) === value.slice(5);
}

export function readFrame(text) {
  if (typeof text !== "string" || text.length > MAX_FRAME || utf8.encode(text).byteLength > MAX_FRAME) {
    throw new Error("size");
  }
  const frame = JSON.parse(text);
  const count = Object.keys(frame).length;
  switch (frame?.op) {
    case "listen":
      if (count === (frame.trickle === true ? 4 : 3) && Array.isArray(frame.peers) && frame.peers.length <= 64 &&
          new Set(frame.peers).size === frame.peers.length && frame.peers.every(isKey) &&
          typeof frame.signature === "string") return frame;
      break;
    case "offer":
      if (count === (frame.trickle === true ? 5 : 4) && isKey(frame.key) && signal(frame.signal) &&
          typeof frame.signature === "string") return frame;
      break;
    case "ice":
      if (count === 3 && isKey(frame.id) && signal(frame.signal, true)) return frame;
      break;
    case "ack":
      if (count === 2 && isKey(frame.id)) return frame;
      break;
    case "answer":
      if (count === 3 && isKey(frame.id) && signal(frame.signal)) return frame;
      break;
  }
  throw new Error("frame");
}
