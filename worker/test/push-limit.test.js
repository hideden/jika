import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {test} from "node:test";
import {limitPush} from "../src/push-limit.js";

const destination = {environment: "sandbox", topic: "dev.hideden.jika-mac", token: "55".repeat(32)};

test("registered hosts and invitations share a hashed key for their APNs destination", async () => {
  const calls = [];
  const env = {PUSH_DESTINATION_LIMIT: {async limit(input) {
    calls.push(input);
    return {success: true};
  }}};
  for (const fields of [{owner: "first", sender: "registered"}, {owner: "second", mode: "guest"},
    {environment: "production"}, {topic: "dev.hideden.jika-ios"}, {token: "11".repeat(32)}]) {
    assert.equal(await limitPush(env, {...destination, ...fields}), null);
  }
  const expected = createHash("sha256").update("destination:sandbox:dev.hideden.jika-mac:" + destination.token).digest("hex");
  assert.deepEqual(calls[0], {key: expected});
  assert.deepEqual(calls[1], calls[0]);
  assert.equal(new Set(calls.map(input => input.key)).size, 4);
});

test("native rate limit exhaustion returns a conservative retry window", async () => {
  const env = {PUSH_DESTINATION_LIMIT: {limit: async () => ({success: false})}};
  const result = await limitPush(env, destination);
  assert.equal(result.status, 429);
  assert.equal(result.headers.get("Retry-After"), "60");
  assert.equal(result.headers.get("Cache-Control"), "no-store");
  assert.deepEqual(await result.json(), {error: "PushRateLimited"});
});

test("missing, broken or malformed bindings fail closed without revealing the target", async () => {
  for (const binding of [undefined, {limit() { throw Error(destination.token); }}, {limit: async () => ({success: "false"})}]) {
    const result = await limitPush({PUSH_DESTINATION_LIMIT: binding}, destination);
    assert.equal(result.status, 503);
    assert.deepEqual(await result.json(), {error: "GatewayConfiguration"});
  }
});
