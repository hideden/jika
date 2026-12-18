import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {before, test} from "node:test";
import {fileURLToPath} from "node:url";
import {Miniflare, convertV4MiniflareOptions} from "miniflare";
import {handleRequest} from "../src/index.js";
import {providerToken} from "../src/apns.js";

const encoder = new TextEncoder();
const macTopic = "dev.hideden.jika-mac";
const iosTopic = "dev.hideden.jika-ios";
const devMacTopic = "dev.hideden.jika-mac.dev";
const devIosTopic = "dev.hideden.jika-ios.dev";
const debugBuild = {environment: "sandbox", mac: devMacTopic, ios: devIosTopic};
const releaseBuild = {environment: "production", mac: macTopic, ios: iosTopic};
const builds = [debugBuild, releaseBuild, {...releaseBuild, environment: "sandbox"}];
const signal = "PLS1." + Buffer.alloc(130, 37).toString("base64");
const rawToken = "55".repeat(32);
const deliveryDiagnostics = {"X-JIKA-Diagnostics": "apns-delivery-v1"};
const noticeBodyKey = {
  JIKA_CONNECTION_REQUEST: "notification.connection.request.body",
  JIKA_CONNECTION_REPLY: "notification.connection.response.body",
  JIKA_REGISTRATION_REQUEST: "notification.registration.request.body",
  JIKA_REGISTRATION_REPLY: "notification.registration.response.body",
  JIKA_GUEST_REQUEST: "notification.guest.request.body",
  JIKA_GUEST_REPLY: "notification.guest.response.body"
};
const allowPush = {limit: async () => ({success: true})};
let mac, phone, apple, env;

async function publicKey(key) {
  return Buffer.from(await crypto.subtle.exportKey("raw", key.publicKey)).toString("base64url");
}

before(async () => {
  [mac, phone] = await Promise.all([0, 1].map(() => crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"])));
  apple = await crypto.subtle.generateKey({name: "ECDSA", namedCurve: "P-256"}, true, ["sign", "verify"]);
  const p8 = Buffer.from(await crypto.subtle.exportKey("pkcs8", apple.privateKey)).toString("base64");
  env = {APNS_ENVIRONMENT: "sandbox",
    APNS_KEY_ID: "T000000001", APNS_TEAM_ID: "T000000002",
    APNS_PRIVATE_KEY: ["-----BEGIN PRIVATE KEY-----", p8, "-----END PRIVATE KEY-----"].join("\n")};
});

async function sign(key, type, value) {
  const body = Buffer.from(JSON.stringify(value)).toString("base64url");
  const bytes = encoder.encode("jika.push." + type + ".v1." + body);
  const signature = Buffer.from(await crypto.subtle.sign("Ed25519", key.privateKey, bytes)).toString("base64url");
  return {body, signature};
}

async function envelope({sender = phone, issuer = mac, requestKey = sender, target = macTopic,
                         grantFields = {}, messageFields = {}, type = "request"} = {}) {
  const grant = await sign(issuer, "grant", {owner: await publicKey(mac), environment: "sandbox", topic: target, token: rawToken,
    sender: await publicKey(sender), ...grantFields});
  const request = await sign(requestKey, type, {grant: grant.signature,
    expires: Math.floor(Date.now() / 1000) + 120, signal, ...messageFields});
  return {grant, request};
}

async function run(data, send, bindings = env, headers = {}) {
  const request = new Request("https://jika.example/push", {
    method: "POST", headers: {"Content-Type": "application/json", ...headers}, body: JSON.stringify(data)});
  return handleRequest(request, {PUSH_DESTINATION_LIMIT: allowPush, ...bindings}, send);
}

async function rejectBeforeAPNs(data, status, reason, bindings = env) {
  let forwarded = false;
  const response = await run(data, () => { forwarded = true; }, bindings);
  assert.equal(forwarded, false);
  assert.equal(response.status, status);
  assert.deepEqual(await response.json(), {error: reason});
}

function assertNotification(init, fields, category) {
  const aps = {"content-available": 1};
  if (category) {
    aps.alert = {"loc-key": noticeBodyKey[category]};
    aps.category = category;
  }
  assert.equal(init.headers["apns-push-type"], category ? "alert" : "background");
  assert.equal(init.headers["apns-priority"], category ? "10" : "5");
  assert.deepEqual(JSON.parse(init.body), {aps, ...fields});
}

test("every Mac notification body resolves a catalog key in both app languages", async () => {
  const path = new URL("../../shared/JIKA/Localizable.xcstrings", import.meta.url);
  const {strings} = JSON.parse(await readFile(path, "utf8"));
  for (const language of ["ja", "en"]) {
    for (const key of Object.values(noticeBodyKey)) {
      assert.match(key, /^notification\.(connection|registration|guest)\.(request|response)\.body$/);
      const translation = strings[key]?.localizations?.[language]?.stringUnit?.value;
      assert.ok(translation, language + " notification text is missing for: " + key);
      assert.doesNotMatch(translation, /JIKA_|%@/);
      if (language === "ja") assert.match(translation, /[\p{Script=Han}\p{Script=Hiragana}]/u);
    }
  }
});

test("forwards a registered Offer with a valid provider JWT and exact background payload", async () => {
  const response = await run(await envelope(), async (url, init) => {
    assert.equal(url, "https://api.sandbox.push.apple.com/3/device/" + rawToken);
    assert.equal(init.method, "POST");
    assert.equal(init.redirect, "manual");
    assert.equal(init.headers["apns-topic"], macTopic);
    assert.equal(init.headers["apns-push-type"], "background");
    assert.equal(init.headers["apns-priority"], "5");
    assert.ok(Number(init.headers["apns-expiration"]) > Date.now() / 1000);
    assert.deepEqual(JSON.parse(init.body), {aps: {"content-available": 1}, s: signal});
    const [head, claims, signature] = init.headers.authorization.slice("bearer ".length).split(".");
    assert.deepEqual(JSON.parse(Buffer.from(head, "base64url")), {alg: "ES256", kid: env.APNS_KEY_ID});
    const payload = JSON.parse(Buffer.from(claims, "base64url"));
    assert.equal(payload.iss, env.APNS_TEAM_ID);
    assert.ok(Math.abs(Date.now() / 1000 - payload.iat) < 5);
    assert.ok(await crypto.subtle.verify({name: "ECDSA", hash: "SHA-256"}, apple.publicKey,
      Buffer.from(signature, "base64url"), encoder.encode(head + "." + claims)));
    return new Response(null, {status: 200});
  });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("X-JIKA-APNS-Presentation"), null);
  assert.deepEqual(await response.json(), {accepted: true});
});

test("registered sandbox Mac Offers opt in to actionable alerts with a signed display name", async () => {
  const presentation = "connection-alert-v1";
  const category = "JIKA_CONNECTION_REQUEST";
  const senderName = "Duo “Café”";
  const alert = {"loc-key": noticeBodyKey[category]};
  for (const [name, expectedAlert] of [
    ["  " + senderName + "  ", {...alert, title: senderName}],
    [undefined, alert], ["  ", alert], ["x\ny", alert],
    ["\u202eDuo", alert], ["€".repeat(33), alert]
  ]) {
    const data = await envelope({grantFields: {owner: await publicKey(mac)}, messageFields: {presentation, senderName: name}});
    const result = await run(data, async (_, init) => {
      assert.equal(init.headers["apns-push-type"], "alert");
      assert.equal(init.headers["apns-priority"], "10");
      assert.deepEqual(JSON.parse(init.body), {aps: {"content-available": 1, alert: expectedAlert, category}, s: signal});
      return new Response(null, {headers: {"apns-unique-id": "delivery-id"}});
    }, env, deliveryDiagnostics);
    assert.equal(result.status, 200);
    assert.equal(result.headers.get("apns-unique-id"), "delivery-id");
    assert.equal(result.headers.get("X-JIKA-APNS-Presentation"), "alert-10");
  }
  await rejectBeforeAPNs(await envelope({target: iosTopic, messageFields: {presentation, senderName}}), 403, "DestinationDenied");

  const data = await envelope();
  const fields = JSON.parse(Buffer.from(data.request.body, "base64url"));
  data.request.body = Buffer.from(JSON.stringify({...fields, presentation, senderName})).toString("base64url");
  await rejectBeforeAPNs(data, 403, "Unauthorized");

  const rejected = await run(await envelope({messageFields: {presentation}}),
    () => Response.json({reason: "BadDeviceToken"}, {status: 400}));
  assert.equal(rejected.status, 502);
  assert.equal(rejected.headers.get("X-JIKA-APNS-Presentation"), null);
});

test("preserves a large encrypted Offer by omitting its sender name, then its banner if necessary", async () => {
  const category = "JIKA_CONNECTION_REQUEST";
  const aps = {"content-available": 1, alert: {"loc-key": noticeBodyKey[category]}, category};
  const free = 4096 - Buffer.byteLength(JSON.stringify({aps, s: "PLS1."}));
  const almostFull = "PLS1." + "YWFh".repeat(Math.floor(free / 4));
  const messageFields = {signal: almostFull, presentation: "connection-alert-v1", senderName: "Duo"};
  const result = await run(await envelope({messageFields}), async (_, init) => {
    assert.equal(init.headers["apns-priority"], "10");
    assert.deepEqual(JSON.parse(init.body), {aps, s: almostFull});
    assert.ok(Buffer.byteLength(init.body) <= 4096);
    return new Response();
  });
  assert.equal(result.status, 200);
  const larger = almostFull + "YWFh";
  const fallback = await run(await envelope({messageFields: {...messageFields, signal: larger}}), (_, init) => {
    assertNotification(init, {s: larger});
    return new Response();
  });
  assert.equal(fallback.status, 200);
  assert.equal(fallback.headers.get("X-JIKA-APNS-Presentation"), null);
});

test("concurrent requests reuse the provider token until the refresh interval", async () => {
  const now = Math.floor(Date.now() / 1000);
  const first = providerToken(env, now);
  assert.equal(providerToken(env, now + 30), first);
  const refreshed = providerToken(env, now + 2701);
  assert.notEqual(await first, await refreshed);
});

test("requires the owner's grant, the granted sender and the same destination", async () => {
  await rejectBeforeAPNs(await envelope({issuer: phone}), 403, "Unauthorized");
  await rejectBeforeAPNs(await envelope({requestKey: mac}), 403, "Unauthorized");
  const first = await envelope();
  const second = await envelope({grantFields: {token: "64".repeat(32)}});
  await rejectBeforeAPNs({grant: second.grant, request: first.request}, 403, "Unauthorized");
  const modified = {...first.request, body: Buffer.from(JSON.stringify({signal: "PLS1.bm8="})).toString("base64url")};
  await rejectBeforeAPNs({...first, request: modified}, 403, "Unauthorized");
});

test("paired return grants deliver only Mac-signed, session-scoped replies through APNs", async () => {
  const session = crypto.randomUUID();
  const owner = await publicKey(phone);
  const grantFields = {owner, purpose: "bilateral-answer"};
  const credentials = {issuer: phone, sender: mac, target: iosTopic, grantFields};
  const messageFields = {session, kind: "answer"};
  const frame = Buffer.from("opaque enrollment reply").toString("base64url");
  for (const {environment, mac: macTarget, ios: iosTarget} of builds) {
    for (const target of [macTarget, iosTarget]) {
      for (const [kind, payload] of [["answer", signal], ["enrollment-reply", frame]]) {
        const wire = await envelope({...credentials, target, grantFields: {...grantFields, environment},
          messageFields: {session, kind, signal: payload}});
        const res = await run(wire, (url, init) => {
          const host = environment === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
          assert.equal(url, "https://" + host + "/3/device/" + rawToken);
          assert.equal(init.headers["apns-topic"], target);
          assert.equal(init.headers["apns-push-type"], "background");
          assert.equal(init.headers["apns-priority"], "5");
          assert.deepEqual(JSON.parse(init.body), {aps: {"content-available": 1}, kind, session, s: payload});
          return new Response(null, {headers: {"apns-unique-id": "receipt"}});
        }, {...env, APNS_ENVIRONMENT: environment}, deliveryDiagnostics);
        assert.equal(res.status, 200);
        assert.equal(res.headers.get("apns-unique-id"), environment === "sandbox" ? "receipt" : null);
      }
    }
  }
  await rejectBeforeAPNs(await envelope({...credentials, requestKey: phone, messageFields}), 403, "Unauthorized");
  await rejectBeforeAPNs(await envelope({...credentials, target: "dev.unknown", messageFields}), 403, "DestinationDenied");
  await rejectBeforeAPNs(await envelope({...credentials, grantFields: {...grantFields, token: undefined}, messageFields}), 403, "DestinationDenied");
  for (const [fields, reason] of [[{session: "other"}, "InvalidSession"], [{kind: "offer"}, "InvalidSignal"],
    [{kind: "enrollment-reply", signal: "plain text"}, "MalformedEnvelope"]]) {
    await rejectBeforeAPNs(await envelope({...credentials, messageFields: {...messageFields, ...fields}}), 400, reason);
  }
  const tooBig = await envelope({...credentials, messageFields: {...messageFields, signal: "PLS1." + "YWFh".repeat(1024)}});
  await rejectBeforeAPNs(tooBig, 413, "PayloadTooLarge");
  const blocked = await envelope({...credentials, messageFields});
  await rejectBeforeAPNs(blocked, 429, "PushRateLimited", {...env, PUSH_DESTINATION_LIMIT: {limit: async () => ({success: false})}});

});

test("either a signed return grant or a signed reply enables Mac reply banners, including for existing pairs", async () => {
  const owner = await publicKey(phone);
  const session = crypto.randomUUID();
  const registration = Buffer.from("opaque registration result").toString("base64url");
  for (const {environment, mac: macTarget, ios: iosTarget} of builds) {
    for (const target of [macTarget, iosTarget]) {
      for (const [kind, s, category] of [
        ["answer", signal, "JIKA_CONNECTION_REPLY"], ["enrollment-reply", registration, "JIKA_REGISTRATION_REPLY"]
      ]) {
        for (const optIn of ["sender", "recipient"]) {
          const grantFields = {owner, purpose: "bilateral-answer", environment};
          const messageFields = {session, kind, signal: s};
          if (optIn === "recipient") grantFields.macAlerts = true;
          else messageFields.presentation = "mac-reply-alert-v1";
          const wire = await envelope({issuer: phone, sender: mac, target, grantFields, messageFields});
          const response = await run(wire, (_, init) => {
            assertNotification(init, {kind, session, s}, target === macTarget ? category : null);
            return new Response();
          }, {...env, APNS_ENVIRONMENT: environment});
          assert.equal(response.status, 200);
        }
      }
    }
  }
});

test("restricts APNs environment, topic, device-token characters and signed deadline", async () => {
  for (const grantFields of [{environment: "production"}, {topic: "dev.unsigned"}, {token: "../untrusted"}]) {
    await rejectBeforeAPNs(await envelope({grantFields}), 403, "DestinationDenied");
  }
  await rejectBeforeAPNs(await envelope({target: devIosTopic}), 403, "DestinationDenied");
  for (const topic of [devMacTopic, devIosTopic]) {
    const grantFields = {environment: "production", purpose: "bilateral-answer", topic};
    await rejectBeforeAPNs(await envelope({grantFields}), 403, "DestinationDenied", {...env, APNS_ENVIRONMENT: "production"});
  }
  const now = Math.floor(Date.now() / 1000);
  for (const expires of [now, now + 360, String(now + 2)]) {
    await rejectBeforeAPNs(await envelope({messageFields: {expires}}), 400, "InvalidExpiration");
  }
});

test("signed sandbox deliveryTopic selects the Debug app and shares its direct-topic rate limit", async () => {
  const keys = [];
  const bindings = {...env, PUSH_DESTINATION_LIMIT: {limit: async ({key}) => {
    keys.push(key);
    return {success: true};
  }}};
  const override = await envelope({target: macTopic, grantFields: {deliveryTopic: devMacTopic}});
  for (const [grant, topic] of [
    [override, devMacTopic], [await envelope({target: devMacTopic}), devMacTopic], [await envelope(), macTopic]
  ]) {
    const res = await run(grant, (_, init) => {
      assert.equal(init.headers["apns-topic"], topic);
      return new Response();
    }, bindings);
    assert.equal(res.status, 200);
  }
  assert.equal(keys[0], keys[1]);
  assert.notEqual(keys[0], keys[2]);

  const fields = JSON.parse(Buffer.from(override.grant.body, "base64url"));
  delete fields.deliveryTopic;
  const edited = {...override.grant, body: Buffer.from(JSON.stringify(fields)).toString("base64url")};
  await rejectBeforeAPNs({...override, grant: edited}, 403, "Unauthorized");
  for (const [topic, deliveryTopic, environment] of [
    [macTopic, devMacTopic, "production"], [macTopic, devIosTopic, "sandbox"],
    [macTopic, "unrelated.bundle", "sandbox"], [devMacTopic, devMacTopic, "sandbox"],
    [macTopic, macTopic, "sandbox"], [macTopic, null, "sandbox"]
  ]) {
    const invalid = await envelope({grantFields: {topic, deliveryTopic, environment}});
    await rejectBeforeAPNs(invalid, 403, "DestinationDenied", {...env, APNS_ENVIRONMENT: environment});
  }
  const session = crypto.randomUUID();
  const wire = await envelope({issuer: phone, sender: mac, target: iosTopic,
    grantFields: {owner: await publicKey(phone), purpose: "bilateral-answer", deliveryTopic: devIosTopic},
    messageFields: {kind: "answer", session, presentation: "mac-reply-alert-v1"}});
  const reply = await run(wire, (_, init) => {
    assert.equal(init.headers["apns-topic"], devIosTopic);
    assertNotification(init, {kind: "answer", session, s: signal});
    return new Response();
  });
  assert.equal(reply.status, 200);
});

test("only authorized Offers consume the destination budget and a denied reservation stops delivery", async () => {
  let reservations = 0;
  const bindings = {...env, PUSH_DESTINATION_LIMIT: {async limit() {
    reservations++;
    return {success: false};
  }}};
  await rejectBeforeAPNs(await envelope({requestKey: mac}), 403, "Unauthorized", bindings);
  assert.equal(reservations, 0);
  await rejectBeforeAPNs(await envelope(), 429, "PushRateLimited", bindings);
  assert.equal(reservations, 1);
});

test("checks the final APNs JSON size and bounds the incoming body", async () => {
  const max = 4096 - Buffer.byteLength(JSON.stringify({aps: {"content-available": 1}, s: "PLS1."}));
  const nearLimit = "PLS1." + "YWFh".repeat(Math.floor(max / 4));
  assert.equal((await run(await envelope({messageFields: {signal: nearLimit}}), () => new Response())).status, 200);
  await rejectBeforeAPNs(await envelope({messageFields: {signal: nearLimit + "YWFh"}}), 413, "PayloadTooLarge");
  await rejectBeforeAPNs({unexpected: "a".repeat(11 * 1024)}, 413, "EnvelopeTooLarge");
  await rejectBeforeAPNs(await envelope({messageFields: {signal: "not sealed"}}), 400, "InvalidSignal");
});

test("returns actionable APNs errors without reflecting the token or upstream details", async () => {
  for (const [status, reason, expected] of [[410, "Unregistered", "Unregistered"], [400, "BadDeviceToken", "BadDeviceToken"],
                                           [503, rawToken, "APNsRejected"]]) {
    const response = await run(await envelope(), () => Response.json({reason, token: rawToken}, {
      status, headers: {"apns-unique-id": "rejected-request"}
    }), env, deliveryDiagnostics);
    assert.equal(response.status, 502);
    assert.equal(response.headers.get("apns-unique-id"), null);
    assert.deepEqual(await response.json(), {error: expected, apnsStatus: status});
  }
  const response = await run(await envelope(), async () => { throw new Error(rawToken); });
  assert.deepEqual(await response.json(), {error: "APNsUnreachable"});
});

test("malformed input and missing secrets fail before making a network request", async () => {
  await rejectBeforeAPNs({}, 400, "MalformedEnvelope");
  await rejectBeforeAPNs({grant: {body: "????", signature: ""}}, 400, "MalformedEnvelope");
  await rejectBeforeAPNs(await envelope(), 503, "GatewayConfiguration", {...env, APNS_PRIVATE_KEY: "bad key"});
  await rejectBeforeAPNs(await envelope({grantFields: {owner: undefined}}), 400, "MalformedEnvelope");
});

test("Mac QR registration validates the invitation and encrypted frame before sending directly to Apple", async () => {
  const id = crypto.randomUUID(), attempt = crypto.randomUUID();
  const expires = Math.floor(Date.now() / 1000) + 120;
  const ticketFields = {owner: await publicKey(mac), inviter: await publicKey(phone), mode: "registration",
    transport: "push-v1", environment: "sandbox", topic: macTopic, token: rawToken,
    context: Buffer.alloc(32, 6).toString("base64url"), expires, id};
  const frame = Buffer.from("opaque enrollment request").toString("base64url");
  async function wire(fields = {}, proofFields = {}, key = phone, ciphertext = frame) {
    const ticket = await sign(mac, "exchange-ticket", {...ticketFields, ...fields});
    const digest = await crypto.subtle.digest("SHA-256", encoder.encode(ciphertext));
    const proof = await sign(key, "exchange-phone", {id, attempt, mode: "registration", role: "phone",
      op: "enroll", ticket: ticket.signature, digest: Buffer.from(digest).toString("base64url"), ...proofFields});
    return {ticket, role: "phone", proof, frame: ciphertext};
  }
  const valid = await wire();
  const send = (data, fetch, bindings = {}) => handleRequest(new Request("https://relay/exchange/notify",
    answerRequest(data)), {...env, PUSH_DESTINATION_LIMIT: allowPush, ...bindings}, fetch);
  const res = await send(valid, (url, init) => {
    assert.equal(url, "https://api.sandbox.push.apple.com/3/device/" + rawToken);
    assert.equal(init.headers["apns-topic"], macTopic);
    assertNotification(init, {x: valid.proof, frame});
    return new Response();
  });
  assert.equal(res.status, 200);
  for (const {environment, mac: topic} of builds) {
    const capableMac = await wire({environment, topic, macAlerts: true});
    const response = await send(capableMac, (_, init) => {
      assert.equal(init.headers["apns-topic"], topic);
      assertNotification(init, {x: capableMac.proof, frame}, "JIKA_REGISTRATION_REQUEST");
      return new Response();
    }, {APNS_ENVIRONMENT: environment});
    assert.equal(response.status, 200);
  }
  for (const data of [
    {...valid, frame: frame + "AAAA"}, await wire({mode: "guest"}), await wire({transport: undefined}),
    await wire({environment: "production"}), await wire({topic: iosTopic}), await wire({}, {}, mac),
    await wire({}, {op: "notify"}), await wire({}, {attempt: "invalid"})
  ]) {
    const rejected = await send(data, () => assert.fail("invalid invitation forwarded"));
    assert.equal(rejected.status, 403);
  }
  const largeFrame = await wire({}, {}, phone, Buffer.alloc(4096).toString("base64url"));
  assert.equal((await send(largeFrame, () => assert.fail("oversize frame forwarded"))).status, 413);
  assert.equal((await send(valid, () => assert.fail("over-budget frame forwarded"), {
    PUSH_DESTINATION_LIMIT: {limit: async () => ({success: false})}
  })).status, 429);
});

function answerRequest(wire) {
  return {method: "POST", headers: {"content-type": "application/json"}, body: JSON.stringify(wire)};
}

test("only active push endpoints are exposed", async () => {
  for (const path of ["/answer", "/wait", "/exchange/socket"]) {
    const response = await handleRequest(new Request("https://relay" + path), {},
      () => assert.fail("obsolete endpoint sent a push"));
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), {error: "NotFound"});
  }
  await rejectBeforeAPNs(await envelope({grantFields: {purpose: "answer", receiver: await publicKey(phone),
    token: undefined}}), 403, "DestinationDenied");
});

test("each gateway accepts independent Mac hosts only in its own APNs environment", async () => {
  const independent = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  const owner = await publicKey(independent);
  const production = await crypto.subtle.generateKey({name: "ECDSA", namedCurve: "P-256"}, true, ["sign", "verify"]);
  const p8 = Buffer.from(await crypto.subtle.exportKey("pkcs8", production.privateKey)).toString("base64");
  const sandbox = env;
  const release = {...sandbox, APNS_ENVIRONMENT: "production", APNS_KEY_ID: "T000000003",
    APNS_PRIVATE_KEY: ["-----BEGIN PRIVATE KEY-----", p8, "-----END PRIVATE KEY-----"].join("\n")};
  for (const [bindings, otherGateway] of [[release, sandbox], [sandbox, release]]) {
    const environment = bindings.APNS_ENVIRONMENT;
    const target = environment === "sandbox" ? devMacTopic : macTopic;
    const data = await envelope({issuer: independent, target, grantFields: {owner, environment},
      messageFields: {presentation: "connection-alert-v1", senderName: "test-duo"}});
    await rejectBeforeAPNs(data, 403, "DestinationDenied", otherGateway);
    await rejectBeforeAPNs(data, 503, "GatewayConfiguration", {...bindings, APNS_PRIVATE_KEY: undefined});
    const result = await run(data, async (url, init) => {
      const server = environment === "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com";
      assert.equal(url, "https://" + server + "/3/device/" + rawToken);
      assert.equal(init.headers["apns-topic"], target);
      assert.equal(init.headers["apns-push-type"], "alert");
      assert.equal(init.headers["apns-priority"], "10");
      assert.deepEqual(JSON.parse(init.body), {aps: {"content-available": 1, category: "JIKA_CONNECTION_REQUEST",
        alert: {"loc-key": noticeBodyKey.JIKA_CONNECTION_REQUEST, title: "test-duo"}}, s: signal});
      const [head, claims, signature] = init.headers.authorization.slice("bearer ".length).split(".");
      const key = environment === "production" ? production : apple;
      assert.equal(JSON.parse(Buffer.from(head, "base64url")).kid, bindings.APNS_KEY_ID);
      assert.ok(await crypto.subtle.verify({name: "ECDSA", hash: "SHA-256"}, key.publicKey,
        Buffer.from(signature, "base64url"), encoder.encode(head + "." + claims)));
      return new Response(null, {status: 200, headers: {"apns-unique-id": "opaque-delivery/log+id=", "apns-id": "unrelated"}});
    }, bindings, deliveryDiagnostics);
    assert.equal(result.status, 200);
    assert.equal(result.headers.get("apns-unique-id"), environment === "sandbox" ? "opaque-delivery/log+id=" : null);
    assert.equal(result.headers.get("X-JIKA-APNS-Presentation"), "alert-10");
    assert.equal(result.headers.get("apns-id"), null);
    assert.deepEqual(await result.json(), {accepted: true});
  }
  for (const environment of [undefined, "staging"]) {
    await rejectBeforeAPNs(await envelope({issuer: independent, grantFields: {owner, environment}}),
      503, "GatewayConfiguration", {...env, APNS_ENVIRONMENT: environment});
  }
  await rejectBeforeAPNs(await envelope({issuer: independent}), 403, "Unauthorized");
  await rejectBeforeAPNs(await envelope({issuer: independent, grantFields: {owner: await publicKey(mac)}}), 403, "Unauthorized");
  await rejectBeforeAPNs(await envelope({issuer: independent, grantFields: {owner: null}}), 400, "MalformedEnvelope");
  await rejectBeforeAPNs(await envelope({issuer: independent, grantFields: {owner}, target: iosTopic}), 403, "DestinationDenied");
  await rejectBeforeAPNs(await envelope({issuer: independent, requestKey: mac, grantFields: {owner}}), 403, "Unauthorized");
});

test("delivery log IDs require an opted-in registered sandbox Mac Offer and a bounded Apple receipt", async () => {
  const receipt = "opaque/receipt=";
  for (const [headers, target, value, expected] of [
    [{}, macTopic, receipt, null], [{"X-JIKA-Diagnostics": "off"}, macTopic, receipt, null],
    [deliveryDiagnostics, macTopic, null, null],
    [deliveryDiagnostics, macTopic, "a".repeat(129), null], [deliveryDiagnostics, macTopic, "two values", null],
    [deliveryDiagnostics, macTopic, receipt, receipt]
  ]) {
    const result = await run(await envelope({target}), async () =>
      new Response(null, {headers: value ? {"apns-unique-id": value} : {}}), env, headers);
    assert.equal(result.headers.get("apns-unique-id"), expected);
    assert.deepEqual(await result.json(), {accepted: true});
  }
});

async function channelWire(role, options = {}) {
  const {ticketFields, proofFields, returnFields, proofKey, grantKey, frame, ticketKey} = options;
  const ticketData = {
    owner: await publicKey(mac), inviter: await publicKey(phone), mode: "guest", transport: "channel-v1",
    environment: "sandbox", topic: macTopic, token: rawToken, context: Buffer.alloc(32, 7).toString("base64url"),
    expires: Math.floor(Date.now() / 1000) + 120, id: crypto.randomUUID(), ...ticketFields
  };
  const ticket = await sign(ticketKey ?? mac, "exchange-ticket", ticketData);
  const ciphertext = frame ?? Buffer.from("encrypted WebRTC bootstrap").toString("base64url");
  const attempt = crypto.randomUUID();
  const proofData = {
    id: ticketData.id, attempt, mode: ticketData.mode, role, ticket: ticket.signature,
    op: role === "mac" ? "channel-answer" : "channel-offer",
    digest: Buffer.from(await crypto.subtle.digest("SHA-256", encoder.encode(ciphertext))).toString("base64url")
  };
  let reply;
  if (role === "mac") {
    reply = await sign(grantKey ?? phone, "grant", {
      owner: await publicKey(phone), sender: ticketData.owner, purpose: "exchange-return",
      ticket: ticket.signature, attempt, topic: iosTopic, token: "66".repeat(32),
      environment: "production", expires: ticketData.expires, ...returnFields
    });
    proofData.reply = reply.signature;
  }
  const proof = await sign(proofKey ?? (role === "mac" ? mac : phone), "exchange-" + role, {...proofData, ...proofFields});
  return {role, ticket, proof, frame: ciphertext, reply};
}

function runChannel(wire, environment, send, bindings = {}) {
  return handleRequest(new Request("https://relay/exchange/notify", {
    method: "POST", headers: {"Content-Type": "application/json", ...deliveryDiagnostics}, body: JSON.stringify(wire)
  }), {...env, APNS_ENVIRONMENT: environment, PUSH_DESTINATION_LIMIT: allowPush, ...bindings}, send);
}

test("guest and code invitations exchange encrypted bootstrap frames across two APNs environments", async () => {
  for (const [host, client] of [[debugBuild, releaseBuild], [releaseBuild, debugBuild]]) {
    for (const mode of ["registration", "guest"]) {
      for (const [role, environment, topic] of [
        ["phone", host.environment, host.mac],
        ["mac", client.environment, client.ios], ["mac", client.environment, client.mac]
      ]) {
        const ticketFields = {mode, environment: host.environment, topic: host.mac};
        const wire = await channelWire(role, {ticketFields, returnFields: {environment, topic}});
        const result = await runChannel(wire, environment, (url, init) => {
          const gateway = environment === "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com";
          const token = role === "mac" ? "66".repeat(32) : rawToken;
          assert.equal(url, "https://" + gateway + "/3/device/" + token);
          assert.equal(init.headers["apns-topic"], topic);
          assert.equal(init.headers["apns-priority"], "5");
          assert.equal(init.headers["apns-push-type"], "background");
          assert.deepEqual(JSON.parse(init.body), {aps: {"content-available": 1}, x: wire.proof, frame: wire.frame});
          return new Response(null, {headers: {"apns-unique-id": "invitation-receipt"}});
        });
        assert.equal(result.status, 200);
        const hasReceipt = environment === "sandbox" && role === "phone" && mode === "registration";
        assert.equal(result.headers.get("apns-unique-id"), hasReceipt ? "invitation-receipt" : null);
      }
    }
  }
});

test("legacy-readable invitations and exchange replies deliver to each recipient's signed APNs topic", async () => {
  for (const [host, client] of [[debugBuild, releaseBuild], [releaseBuild, debugBuild], [debugBuild, debugBuild]]) {
    const ticketFields = {topic: macTopic, environment: host.environment, macAlerts: true};
    if (host === debugBuild) ticketFields.deliveryTopic = devMacTopic;
    for (const [role, topic, destination, environment] of [
      ["phone", macTopic, host.mac, host.environment],
      ["mac", macTopic, client.mac, client.environment], ["mac", iosTopic, client.ios, client.environment]
    ]) {
      const returnFields = {topic, environment};
      if (client === debugBuild) returnFields.deliveryTopic = destination;
      if (topic === macTopic) returnFields.macAlerts = true;
      const wire = await channelWire(role, {ticketFields, returnFields});
      const result = await runChannel(wire, environment, (url, init) => {
        assert.equal(new URL(url).hostname, environment === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com");
        assert.equal(init.headers["apns-topic"], destination);
        const category = role === "phone" ? "JIKA_GUEST_REQUEST" : topic === macTopic ? "JIKA_GUEST_REPLY" : null;
        assertNotification(init, {x: wire.proof, frame: wire.frame}, category);
        return new Response();
      });
      assert.equal(result.status, 200);
    }
  }
});

test("invite requests and answers use the signed alert capability of the actual recipient", async () => {
  for (const mode of ["registration", "guest"]) {
    for (const [role, topic, ticketAlerts, replyAlerts, direction] of [
      ["phone", macTopic, true, undefined, "REQUEST"],
      ["mac", macTopic, undefined, true, "REPLY"],
      ["mac", macTopic, true, undefined, null],
      ["mac", iosTopic, true, undefined, null]
    ]) {
      const wire = await channelWire(role, {ticketFields: {mode, macAlerts: ticketAlerts}, returnFields: {topic, macAlerts: replyAlerts}});
      let category;
      if (direction) category = (mode === "registration" ? "JIKA_REGISTRATION_" : "JIKA_GUEST_") + direction;
      const response = await runChannel(wire, role === "mac" ? "production" : "sandbox", (_, init) => {
        assertNotification(init, {x: wire.proof, frame: wire.frame}, category);
        return new Response();
      });
      assert.equal(response.status, 200);
    }
  }
});

test("preserves large exchange frames and bilateral answers when alert metadata exceeds Apple's payload limit", async () => {
  const ticketFields = {macAlerts: true, mode: "registration"};
  const sample = await channelWire("phone", {ticketFields});
  const emptyFrame = {aps: {"content-available": 1}, x: sample.proof, frame: ""};
  const maxFrameBytes = Math.floor((4096 - Buffer.byteLength(JSON.stringify(emptyFrame))) * 3 / 4);
  const wire = await channelWire("phone", {ticketFields, frame: Buffer.alloc(maxFrameBytes).toString("base64url")});
  const exchange = await runChannel(wire, "sandbox", (_, init) => {
    assertNotification(init, {x: wire.proof, frame: wire.frame});
    assert.ok(Buffer.byteLength(init.body) <= 4096);
    return new Response();
  });
  assert.equal(exchange.status, 200);

  const session = crypto.randomUUID();
  const fields = {kind: "answer", session, s: "PLS1."};
  const budget = 4096 - Buffer.byteLength(JSON.stringify({aps: {"content-available": 1}, ...fields}));
  fields.s += "YWFh".repeat(Math.floor(budget / 4));
  const reply = await envelope({issuer: phone, sender: mac, target: macTopic,
    grantFields: {owner: await publicKey(phone), purpose: "bilateral-answer", macAlerts: true},
    messageFields: {kind: fields.kind, session, signal: fields.s}});
  const delivered = await run(reply, (_, init) => {
    assertNotification(init, fields);
    assert.ok(Buffer.byteLength(init.body) <= 4096);
    return new Response();
  });
  assert.equal(delivered.status, 200);
});

test("exchange frames require both signed roles, the selected reply grant, and a live invitation", async () => {
  const deniedSend = () => assert.fail("unexpected APNs call");
  const otherWire = await channelWire("mac");
  const offer = await channelWire("phone");
  const now = Math.floor(Date.now() / 1000);
  const fixtures = [
    [await channelWire("phone", {ticketKey: phone}), "sandbox", 403],
    [await channelWire("phone", {proofKey: mac}), "sandbox", 403],
    [await channelWire("phone", {ticketFields: {topic: devIosTopic}}), "sandbox", 403],
    [await channelWire("mac", {ticketFields: {topic: devMacTopic, environment: "production"}}), "production", 403],
    [await channelWire("mac", {ticketFields: {topic: macTopic, deliveryTopic: devIosTopic}}), "production", 403],
    [await channelWire("mac", {returnFields: {topic: devIosTopic}}), "production", 403],
    [await channelWire("mac", {returnFields: {deliveryTopic: devIosTopic}}), "production", 403],
    [await channelWire("mac", {returnFields: {environment: "sandbox", deliveryTopic: devMacTopic}}), "sandbox", 403],
    [await channelWire("mac", {returnFields: {environment: "sandbox", deliveryTopic: devIosTopic, unexpected: true}}), "sandbox", 403],
    [await channelWire("phone", {ticketFields: {transport: "push-v1"}}), "sandbox", 403],
    [await channelWire("phone", {proofFields: {op: "notify"}}), "sandbox", 403],
    [{...offer, frame: Buffer.from("altered ciphertext").toString("base64url")}, "sandbox", 403],
    [{...offer, reply: otherWire.reply}, "sandbox", 403],
    [await channelWire("mac", {proofKey: phone}), "production", 403],
    [await channelWire("mac", {grantKey: mac}), "production", 403],
    [{...await channelWire("mac"), reply: otherWire.reply}, "production", 403],
    [await channelWire("mac", {returnFields: {ticket: "other"}}), "production", 403],
    [await channelWire("mac", {returnFields: {attempt: crypto.randomUUID()}}), "production", 403],
    [await channelWire("mac", {returnFields: {purpose: "bilateral-answer"}}), "production", 403],
    [await channelWire("mac", {returnFields: {sender: await publicKey(phone)}}), "production", 403],
    [await channelWire("mac", {returnFields: {topic: "unrelated.bundle"}}), "production", 403],
    [await channelWire("mac", {returnFields: {macAlerts: true, other: true, topic: macTopic}}), "production", 403],
    [await channelWire("mac", {returnFields: {token: "../redirect"}}), "production", 403],
    [await channelWire("mac", {returnFields: {expires: now + 600}}), "production", 403],
    [await channelWire("mac", {ticketFields: {expires: now - 5}}), "production", 400],
    [offer, "production", 403],
    [otherWire, "sandbox", 403],
    [await channelWire("phone", {frame: Buffer.alloc(4000).toString("base64url")}), "sandbox", 413]
  ];
  for (const [wire, environment, expectedStatus] of fixtures) {
    const result = await runChannel(wire, environment, deniedSend);
    assert.equal(result.status, expectedStatus);
  }
  const blocked = await runChannel(otherWire, "production", deniedSend, {
    PUSH_DESTINATION_LIMIT: {limit: async () => ({success: false})}
  });
  assert.equal(blocked.status, 429);
});


test("workerd relays an invitation with only APNs credentials and the native rate limiter", {timeout: 20000}, async () => {
  let sent = 0;
  const runtime = new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1",
    modulesRoot: fileURLToPath(new URL("../src/", import.meta.url)),
    modules: ["index.js", "apns.js", "push-limit.js"].map(name => ({
      type: "ESModule", path: fileURLToPath(new URL("../src/" + name, import.meta.url))
    })),
    compatibilityDate: "2026-11-01",
    bindings: env,
    ratelimits: {PUSH_DESTINATION_LIMIT: {namespace_id: "1", simple: {limit: 10, period: 60}}},
    outboundService: async request => {
      assert.equal(request.url, "https://api.sandbox.push.apple.com/3/device/" + rawToken);
      assert.equal(request.headers.get("apns-topic"), macTopic);
      sent++;
      return new Response(null, {headers: {"apns-unique-id": "dev-receipt"}});
    }
  }));
  try {
    const wire = await channelWire("phone", {ticketFields: {mode: "registration"}});
    const response = await runtime.dispatchFetch("https://relay/exchange/notify", {
      method: "POST", headers: {"Content-Type": "application/json", ...deliveryDiagnostics}, body: JSON.stringify(wire)
    });
    assert.equal(response.status, 200, await response.text());
    assert.equal(response.headers.get("apns-unique-id"), "dev-receipt");
    assert.equal(sent, 1);
  } finally {
    await runtime.dispose();
  }
});

test("terminal alerts require an explicit phone grant and relay only a localized category and sealed data", async () => {
  const subscription = crypto.randomUUID();
  const sealed = Buffer.alloc(416, 11).toString("base64url");
  const {strings} = JSON.parse(await readFile(new URL("../../shared/JIKA/Localizable.xcstrings", import.meta.url), "utf8"));
  for (const build of [debugBuild, releaseBuild]) {
    for (const name of ["done", "permission", "question", "auth", "waiting", "error"]) {
      const grantFields = {owner: await publicKey(phone), purpose: "terminal-alert", subscription, environment: build.environment};
      if (build.ios === devIosTopic) grantFields.deliveryTopic = build.ios;
      const kind = "terminal-" + name;
      const wire = await envelope({sender: mac, issuer: phone, target: iosTopic, grantFields,
        messageFields: {signal: sealed, kind, senderName: "never send this", session: "no session ID"}});
      const key = "notification.terminal." + name;
      for (const lang of ["ja", "en"]) assert.ok(strings[key]?.localizations[lang].stringUnit.value);
      const response = await run(wire, async (url, init) => {
        assert.equal(init.headers["apns-push-type"], "alert");
        assert.equal(init.headers["apns-priority"], "10");
        assert.equal(init.headers["apns-topic"], build.ios);
        assert.deepEqual(JSON.parse(init.body), {
          aps: {category: "JIKA_TERMINAL", alert: {"loc-key": key}, sound: "default"}, kind, s: sealed
        });
        return new Response(null, {status: 200});
      }, {...env, APNS_ENVIRONMENT: build.environment});
      assert.equal(response.status, 200);
      assert.equal(response.headers.get("X-JIKA-APNS-Presentation"), "alert-10");
    }
  }
});

test("terminal grant is not interchangeable with a reply or a Mac grant", async () => {
  const grantFields = {owner: await publicKey(phone), purpose: "terminal-alert", subscription: crypto.randomUUID()};
  const messageFields = {kind: "terminal-done", signal: Buffer.alloc(220, 12).toString("base64url"), session: crypto.randomUUID()};
  const options = {sender: mac, issuer: phone, target: iosTopic, grantFields, messageFields};
  await rejectBeforeAPNs(await envelope({...options, target: macTopic}), 403, "DestinationDenied");
  await rejectBeforeAPNs(await envelope({...options, grantFields: {...grantFields, subscription: ""}}), 403, "DestinationDenied");
  await rejectBeforeAPNs(await envelope({...options, grantFields: {...grantFields, purpose: "bilateral-answer"}}), 400, "InvalidSignal");
  await rejectBeforeAPNs(await envelope({...options, requestKey: phone}), 403, "Unauthorized");
  for (const kind of ["answer", "terminal-idle", "terminal-working", "terminal-other", "constructor"]) {
    await rejectBeforeAPNs(await envelope({...options, messageFields: {...messageFields, kind}}), 400, "InvalidSignal");
  }
  for (const invalid of ["YWJj", "A".repeat(3004)]) {
    await rejectBeforeAPNs(await envelope({...options, messageFields: {...messageFields, signal: invalid}}), 400, "InvalidSignal");
  }
  const denied = await run(await envelope(options), () => assert.fail("should not reach APNs"),
    {...env, PUSH_DESTINATION_LIMIT: {limit: async () => ({success: false})}});
  assert.equal(denied.status, 429);
});

test("authorized terminal previews relay only ciphertext, with a localized fallback for iOS", async () => {
  const grantFields = {owner: await publicKey(phone), purpose: "terminal-alert", subscription: crypto.randomUUID(),
    previewKey: Buffer.alloc(32, 7).toString("base64url")};
  const signal = Buffer.alloc(672, 11).toString("base64url");
  const preview = Buffer.alloc(312, 19).toString("base64url");
  const kind = "terminal-done";
  for (const build of [debugBuild, releaseBuild]) {
    const grant = {...grantFields, environment: build.environment};
    if (build.ios === devIosTopic) grant.deliveryTopic = build.ios;
    for (const usePreview of [true, false]) {
      const messageFields = {kind, signal, title: "ignored", body: "ignored", senderName: "ignored"};
      if (usePreview) messageFields.preview = preview;
      const wire = await envelope({sender: mac, issuer: phone, target: iosTopic, grantFields: grant, messageFields});
      const response = await run(wire, async (url, init) => {
        assert.equal(init.headers["apns-topic"], build.ios);
        assert.equal(init.headers["apns-push-type"], "alert");
        const expected = {aps: {category: "JIKA_TERMINAL", alert: {"loc-key": "notification.terminal.done"},
          sound: "default"}, kind, s: signal};
        if (usePreview) {
          expected.aps["mutable-content"] = 1;
          expected.aps.alert.title = "JIKA";
          expected.p = preview;
        }
        assert.deepEqual(JSON.parse(init.body), expected);
        assert.ok(Buffer.byteLength(init.body) <= 4096);
        return new Response(null, {status: 200});
      }, {...env, APNS_ENVIRONMENT: build.environment});
      assert.equal(response.status, 200, await response.text());
    }
  }
});

test("preview capability, event type and wire limits are checked before sending to APNs", async () => {
  const grantFields = {owner: await publicKey(phone), purpose: "terminal-alert", subscription: crypto.randomUUID()};
  const messageFields = {kind: "terminal-done", signal: Buffer.alloc(310, 11).toString("base64url"),
    preview: Buffer.alloc(275, 23).toString("base64url")};
  const options = {sender: mac, issuer: phone, target: iosTopic, grantFields, messageFields};
  await rejectBeforeAPNs(await envelope(options), 403, "DestinationDenied");
  grantFields.previewKey = "AA";
  await rejectBeforeAPNs(await envelope(options), 400, "MalformedEnvelope");
  grantFields.previewKey = Buffer.alloc(32, 42).toString("base64url");
  for (const preview of ["A".repeat(192), "A".repeat(1404), 1, null]) {
    await rejectBeforeAPNs(await envelope({...options, messageFields: {...messageFields, preview}}), 400, "InvalidSignal");
  }
  await rejectBeforeAPNs(await envelope({...options, messageFields: {...messageFields, kind: "terminal-permission"}}),
    400, "InvalidSignal");
  await rejectBeforeAPNs(await envelope({...options, messageFields: {...messageFields, preview: "invalid!"}}),
    400, "MalformedEnvelope");
  await rejectBeforeAPNs(await envelope({...options, messageFields: {...messageFields,
    preview: "A".repeat(1400), signal: "B".repeat(3000)}}), 413, "PayloadTooLarge");
});

test("non-terminal tap targets need a signed capability and the relay receives no display destination", async () => {
  const setup = {sender: mac, issuer: phone, target: iosTopic};
  const grant = {owner: await publicKey(phone), purpose: "terminal-alert", subscription: crypto.randomUUID(),
    previewKey: Buffer.alloc(32, 21).toString("base64url")};
  const signal = Buffer.alloc(880, 37).toString("base64url");
  const preview = Buffer.alloc(381, 44).toString("base64url");
  const kind = "terminal-notice";
  const messageFields = {kind, signal, preview, open: "untrusted", url: "never forward", body: "never forward"};
  for (const flag of [undefined, false, 1, "true"]) {
    const grantFields = {...grant, notificationActions: flag};
    await rejectBeforeAPNs(await envelope({...setup, grantFields, messageFields}), 403, "DestinationDenied");
  }
  const grantFields = {...grant, notificationActions: true};
  for (const withPreview of [true, false]) {
    const wire = await envelope({...setup, grantFields,
      messageFields: {...messageFields, preview: withPreview ? preview : undefined}});
    const response = await run(wire, async (url, init) => {
      const payload = {aps: {category: "JIKA_TERMINAL", alert: {"loc-key": "notification.terminal.notice"},
        sound: "default"}, kind, s: signal};
      if (withPreview) {
        payload.aps["mutable-content"] = 1;
        payload.aps.alert.title = "JIKA";
        payload.p = preview;
      }
      assert.deepEqual(JSON.parse(init.body), payload);
      return new Response(null, {status: 200});
    });
    assert.equal(response.status, 200, await response.text());
  }
  const noKey = await envelope({...setup, grantFields: {...grantFields, previewKey: undefined}, messageFields});
  await rejectBeforeAPNs(noKey, 403, "DestinationDenied");
});
