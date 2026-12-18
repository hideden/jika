import { providerToken, sendPush } from "./apns.js";
import { limitPush } from "./push-limit.js";

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", {fatal: true});
const macTopic = "dev.hideden.jika-mac";
const phoneTopic = "dev.hideden.jika-ios";
const macTopics = new Set([macTopic, macTopic + ".dev"]);
const releaseTopics = new Set([macTopic, phoneTopic]);
// Older Debug installs signed their grants with the original Mac and iOS topics.
const topicsByEnvironment = new Map([
  ["sandbox", new Set([...macTopics, phoneTopic, phoneTopic + ".dev"])],
  ["production", releaseTopics]
]);
const wireLimit = 10 * 1024;
const apnsLimit = 4096;
const sessionFormat = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
// Never forward a title, body or command from a terminal program. The tab
// target is an encrypted, signed blob which only the paired phone can read.
const terminalAlerts = new Map([
  ["terminal-done", "notification.terminal.done"],
  ["terminal-notice", "notification.terminal.notice"],
  ["terminal-permission", "notification.terminal.permission"],
  ["terminal-waiting", "notification.terminal.waiting"],
  ["terminal-question", "notification.terminal.question"],
  ["terminal-auth", "notification.terminal.auth"],
  ["terminal-error", "notification.terminal.error"]
]);
const noticeBodyKey = {
  JIKA_CONNECTION_REQUEST: "notification.connection.request.body",
  JIKA_CONNECTION_REPLY: "notification.connection.response.body",
  JIKA_REGISTRATION_REQUEST: "notification.registration.request.body",
  JIKA_REGISTRATION_REPLY: "notification.registration.response.body",
  JIKA_GUEST_REQUEST: "notification.guest.request.body",
  JIKA_GUEST_REPLY: "notification.guest.response.body"
};

class RequestError extends Error {
  constructor(status, code) {
    super(code);
    this.status = status;
  }
}

function json(value, status) {
  return Response.json(value, {status, headers: {"Cache-Control": "no-store"}});
}

function parseJSON(bytes) {
  try {
    return JSON.parse(decoder.decode(bytes));
  } catch {
    throw new RequestError(400, "MalformedEnvelope");
  }
}

async function limitedBody(request, limit) {
  if (request.headers.get("content-type")?.split(";")[0].trim().toLowerCase() !== "application/json") {
    throw new RequestError(415, "JSONRequired");
  }
  const length = Number(request.headers.get("content-length"));
  if (length > limit) throw new RequestError(413, "EnvelopeTooLarge");
  if (!request.body) throw new RequestError(400, "MalformedEnvelope");
  const reader = request.body.getReader();
  const chunks = [];
  let size = 0;
  while (true) {
    const {value, done} = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      throw new RequestError(413, "EnvelopeTooLarge");
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return parseJSON(bytes);
}

function decodeBase64url(value, expectedLength) {
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]+$/.test(value) ||
      (expectedLength && value.length !== Math.ceil(expectedLength * 4 / 3))) {
    throw new RequestError(400, "MalformedEnvelope");
  }
  const standard = value.replaceAll("-", "+").replaceAll("_", "/");
  let raw;
  try {
    raw = atob(standard);
  } catch {
    throw new RequestError(400, "MalformedEnvelope");
  }
  if (btoa(raw).replace(/=+$/, "") !== standard) throw new RequestError(400, "MalformedEnvelope");
  return Uint8Array.from(raw, ch => ch.charCodeAt(0));
}

function validToken(value) {
  return typeof value === "string" && /^(?:[a-f0-9]{2}){1,256}$/.test(value);
}

async function verifySignature(envelope, type, publicKeyBytes) {
  const signature = decodeBase64url(envelope.signature, 64);
  const key = await crypto.subtle.importKey("raw", publicKeyBytes, "Ed25519", false, ["verify"]);
  const input = encoder.encode("jika.push." + type + ".v1." + envelope.body);
  if (!await crypto.subtle.verify("Ed25519", key, signature, input)) throw new RequestError(403, "Unauthorized");
}

async function verify(envelope, type, publicKeyBytes) {
  const body = decodeBase64url(envelope?.body);
  await verifySignature(envelope, type, publicKeyBytes);
  return parseJSON(body);
}

// Public APNs response names useful for diagnosing provisioning and stale device tokens.
const knownReasons = new Set([
  "BadDeviceToken", "DeviceTokenNotForTopic", "TopicDisallowed", "BadTopic", "Unregistered",
  "InvalidProviderToken", "ExpiredProviderToken", "Forbidden", "TooManyProviderTokenUpdates",
  "TooManyRequests", "PayloadTooLarge", "BadPriority", "BadExpirationDate", "BadPushType",
  "InternalServerError", "ServiceUnavailable", "Shutdown"
]);

async function verifyHostEnvelope(envelope, type, env) {
  const payload = parseJSON(decodeBase64url(envelope?.body));
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) throw new RequestError(400, "MalformedEnvelope");
  if (!topicsByEnvironment.has(env.APNS_ENVIRONMENT)) throw new RequestError(503, "GatewayConfiguration");
  const key = decodeBase64url(payload.owner, 32);
  // The owner, destination and delegates are all covered by this signature.
  // Possession of the signing key does not attest ownership of the APNs token.
  await verifySignature(envelope, type, key);
  // An exchange ticket and its reply can belong to different APNs environments.
  if (!topicsByEnvironment.get(payload.environment)?.has(payload.topic)) throw new RequestError(403, "DestinationDenied");
  if (payload.deliveryTopic === undefined) return payload;
  // Older peers read topic to identify the platform. The signed sandbox override
  // selects the co-installed Debug app for APNs and its rate limit.
  const {deliveryTopic, ...destination} = payload;
  if (payload.environment !== "sandbox" || !releaseTopics.has(payload.topic) ||
      deliveryTopic !== payload.topic + ".dev") throw new RequestError(403, "DestinationDenied");
  return {...destination, topic: deliveryTopic};
}

function checkDestination(env, destination) {
  if (destination.environment !== env.APNS_ENVIRONMENT) throw new RequestError(403, "DestinationDenied");
}

async function authorizePush(wire, env) {
  const grant = await verifyHostEnvelope(wire?.grant, "grant", env);
  checkDestination(env, grant);
  const isReturn = grant.purpose === "bilateral-answer";
  const isTerminal = grant.purpose === "terminal-alert" && !macTopics.has(grant.topic) &&
    typeof grant.subscription === "string" && sessionFormat.test(grant.subscription);
  const validRole = isReturn || isTerminal || (grant.purpose === undefined && macTopics.has(grant.topic));
  if (!validRole || !validToken(grant.token) || grant.sender === grant.owner) throw new RequestError(403, "DestinationDenied");
  const message = await verify(wire.request, "request", decodeBase64url(grant.sender, 32));
  if (message?.grant !== wire.grant.signature) throw new RequestError(403, "Unauthorized");
  const now = Math.floor(Date.now() / 1000);
  if (!Number.isSafeInteger(message.expires) || message.expires <= now || message.expires > now + 330) {
    throw new RequestError(400, "InvalidExpiration");
  }
  return {grant, message, now};
}

function validateSignal(signal) {
  if (typeof signal !== "string" || !/^PLS1\.[A-Za-z0-9+/]+={0,2}$/.test(signal)) {
    throw new RequestError(400, "InvalidSignal");
  }
}

function notificationFor(topic, fields, category, senderName) {
  const background = {aps: {"content-available": 1}, ...fields};
  const fits = notification => encoder.encode(JSON.stringify(notification)).byteLength <= apnsLimit;
  if (macTopics.has(topic) && category) {
    const aps = {...background.aps, category, alert: {"loc-key": noticeBodyKey[category]}};
    if (category === "JIKA_CONNECTION_REQUEST" && typeof senderName === "string" &&
        !/[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/u.test(senderName)) {
      const name = senderName.trim();
      if (name && encoder.encode(name).byteLength <= 96) {
        const named = {aps: {...aps, alert: {...aps.alert, title: name}}, ...fields};
        if (fits(named)) return named;
      }
    }
    const generic = {aps, ...fields};
    if (fits(generic)) return generic;
  }
  // A large signed frame may leave room only for the background envelope.
  if (!fits(background)) throw new RequestError(413, "PayloadTooLarge");
  return background;
}

function wantsDeliveryID(request, destination) {
  return destination.environment === "sandbox" && request.headers.get("X-JIKA-Diagnostics") === "apns-delivery-v1";
}

async function handlePost(request, env, send) {
  const {grant, message, now} = await authorizePush(await limitedBody(request, wireLimit), env);
  if (grant.purpose === "terminal-alert") {
    const key = terminalAlerts.get(message.kind);
    const action = message.kind === "terminal-notice";
    if (action && grant.notificationActions !== true) throw new RequestError(403, "DestinationDenied");
    if (!key || typeof message.signal !== "string" || message.signal.length > 3000 ||
        decodeBase64url(message.signal).length <= 48) throw new RequestError(400, "InvalidSignal");
    const notification = {
      aps: {category: "JIKA_TERMINAL", alert: {"loc-key": key}, sound: "default"},
      kind: message.kind, s: message.signal
    };
    if (message.preview !== undefined) {
      // The phone must authorize previews in its signed grant. The Mac signs
      // both opaque fields. Neither client can supply visible APNs text.
      if (grant.previewKey === undefined) throw new RequestError(403, "DestinationDenied");
      decodeBase64url(grant.previewKey, 32);
      if ((!action && message.kind !== "terminal-done") || typeof message.preview !== "string" ||
          message.preview.length > 1400 || decodeBase64url(message.preview).length <= 144) {
        throw new RequestError(400, "InvalidSignal");
      }
      notification.aps["mutable-content"] = 1;
      notification.aps.alert.title = "JIKA";
      notification.p = message.preview;
      if (encoder.encode(JSON.stringify(notification)).byteLength > apnsLimit) {
        throw new RequestError(413, "PayloadTooLarge");
      }
    }
    return forwardToApple(env, grant, notification, message.expires, now, send, wantsDeliveryID(request, grant));
  }
  if (grant.purpose === "bilateral-answer") {
    if (typeof message.session !== "string" || !sessionFormat.test(message.session)) throw new RequestError(400, "InvalidSession");
    if (message.kind === "answer") validateSignal(message.signal);
    else if (message.kind === "enrollment-reply") decodeBase64url(message.signal);
    else throw new RequestError(400, "InvalidSignal");
    const fields = {kind: message.kind, session: message.session, s: message.signal};
    const category = message.kind === "answer" ? "JIKA_CONNECTION_REPLY" : "JIKA_REGISTRATION_REPLY";
    const banner = grant.macAlerts === true || message.presentation === "mac-reply-alert-v1";
    const notification = notificationFor(grant.topic, fields, banner ? category : null);
    return forwardToApple(env, grant, notification, message.expires, now, send, wantsDeliveryID(request, grant));
  }
  validateSignal(message.signal);
  const category = message.presentation === "connection-alert-v1" ? "JIKA_CONNECTION_REQUEST" : null;
  const notification = notificationFor(grant.topic, {s: message.signal}, category, message.senderName);
  return forwardToApple(env, grant, notification, message.expires, now, send, wantsDeliveryID(request, grant));
}

async function forwardToApple(env, grant, notification, expires, now, send, includeDeliveryID = false) {
  const payload = JSON.stringify(notification);
  let bearer;
  try {
    bearer = await providerToken(env, now);
  } catch {
    throw new RequestError(503, "GatewayConfiguration");
  }
  const blocked = await limitPush(env, grant);
  if (blocked) return blocked;
  let result;
  try {
    result = await sendPush(grant, payload, notification.aps.alert ? "alert" : "background", expires, bearer, send);
  } catch {
    throw new RequestError(502, "APNsUnreachable");
  }
  if (result.status !== 200) {
    const upstream = await result.json().catch(() => null);
    const reason = knownReasons.has(upstream?.reason) ? upstream.reason : "APNsRejected";
    // Preserve the distinction from errors in signatures or gateway credentials.
    return json({error: reason, apnsStatus: result.status}, 502);
  }
  const response = json({accepted: true}, 200);
  if (notification.aps.alert) response.headers.set("X-JIKA-APNS-Presentation", "alert-10");
  if (includeDeliveryID) {
    // Apple's development Delivery Log uses this opaque response field rather than apns-id.
    const id = result.headers.get("apns-unique-id");
    if (id && /^[!-~]{1,128}$/.test(id)) response.headers.set("apns-unique-id", id);
  }
  return response;
}

async function exchangeReplyDestination(wire, ticket, proof, env) {
  if (!wire.reply?.signature || proof.reply !== wire.reply.signature) throw new RequestError(403, "Unauthorized");
  const grant = await verifyHostEnvelope(wire.reply, "grant", env);
  const hasMacAlerts = grant.macAlerts !== undefined;
  if ((hasMacAlerts && (grant.macAlerts !== true || !macTopics.has(grant.topic))) ||
      Object.keys(grant).length !== (hasMacAlerts ? 10 : 9) || grant.owner === ticket.owner ||
      grant.purpose !== "exchange-return" || grant.sender !== ticket.owner || grant.ticket !== wire.ticket.signature ||
      grant.attempt !== proof.attempt || grant.expires !== ticket.expires ||
      !validToken(grant.token)) throw new RequestError(403, "DestinationDenied");
  return grant;
}

async function keyExchange(request, env, send) {
  const wire = await limitedBody(request, wireLimit);
  const ticket = await verifyHostEnvelope(wire?.ticket, "exchange-ticket", env);
  const now = Math.floor(Date.now() / 1000);
  if (!macTopics.has(ticket.topic) || !validToken(ticket.token) ||
      typeof ticket.id !== "string" || !sessionFormat.test(ticket.id) ||
      !["registration", "guest"].includes(ticket.mode)) throw new RequestError(403, "DestinationDenied");
  if (!Number.isSafeInteger(ticket.expires) || ticket.expires <= now || ticket.expires > now + 330) {
    throw new RequestError(400, "InvalidExpiration");
  }

  const phoneKey = decodeBase64url(ticket.inviter, 32);
  decodeBase64url(ticket.context, 32);
  const isReply = wire.role === "mac";
  if (!isReply && wire.role !== "phone") throw new RequestError(403, "Unauthorized");
  let operation;
  if (ticket.transport === "channel-v1") {
    operation = isReply ? "channel-answer" : "channel-offer";
  } else if (ticket.transport === "push-v1" && ticket.mode === "registration" && !isReply) {
    operation = "enroll";
  } else {
    throw new RequestError(403, "DestinationDenied");
  }

  const key = isReply ? decodeBase64url(ticket.owner, 32) : phoneKey;
  const proof = await verify(wire.proof, "exchange-" + wire.role, key);
  if (proof?.ticket !== wire.ticket.signature || proof.id !== ticket.id || proof.mode !== ticket.mode ||
      proof.role !== wire.role || proof.op !== operation || typeof proof.attempt !== "string" ||
      !sessionFormat.test(proof.attempt) || Object.keys(proof).length !== (isReply ? 8 : 7) ||
      (!isReply && wire.reply !== undefined)) throw new RequestError(403, "Unauthorized");
  const destination = isReply ? await exchangeReplyDestination(wire, ticket, proof, env) : ticket;
  checkDestination(env, destination);
  decodeBase64url(wire.frame);
  const expected = decodeBase64url(proof.digest, 32);
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(wire.frame)));
  if (!digest.every((byte, i) => byte === expected[i])) throw new RequestError(403, "Unauthorized");
  const category = ticket.mode === "registration"
    ? (isReply ? "JIKA_REGISTRATION_REPLY" : "JIKA_REGISTRATION_REQUEST")
    : (isReply ? "JIKA_GUEST_REPLY" : "JIKA_GUEST_REQUEST");
  const fields = {x: {body: wire.proof.body, signature: wire.proof.signature}, frame: wire.frame};
  const payload = notificationFor(destination.topic, fields, destination.macAlerts === true ? category : null);
  const includeDeliveryID = operation === "channel-offer" && ticket.mode === "registration" && wantsDeliveryID(request, destination);
  return forwardToApple(env, destination, payload, ticket.expires, now, send, includeDeliveryID);
}

export async function handleRequest(request, env, send = fetch) {
  const path = new URL(request.url).pathname;
  try {
    if (path !== "/push" && path !== "/exchange/notify") throw new RequestError(404, "NotFound");
    if (request.method !== "POST") throw new RequestError(405, "MethodNotAllowed");
    if (path === "/exchange/notify") return await keyExchange(request, env, send);
    return await handlePost(request, env, send);
  } catch (error) {
    if (error instanceof RequestError) return json({error: error.message}, error.status);
    return json({error: "GatewayError"}, 500);
  }
}

export default {
  fetch(request, env) {
    return handleRequest(request, env);
  }
};
