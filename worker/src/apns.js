const encoder = new TextEncoder();
const refreshAfterSeconds = 45 * 60;
const cachedProviders = new Map();

function base64url(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

async function signProviderToken(env, now) {
  if (!/^[A-Z0-9]{10}$/.test(env.APNS_KEY_ID ?? "") ||
      !/^[A-Z0-9]{10}$/.test(env.APNS_TEAM_ID ?? "")) {
    throw new Error("Invalid provider IDs");
  }
  const pem = env.APNS_PRIVATE_KEY?.trim();
  const match = /^-----BEGIN PRIVATE KEY-----\s+([A-Za-z0-9+/=\s]+)\s+-----END PRIVATE KEY-----$/.exec(pem);
  if (!match) throw new Error("Missing PKCS#8 key");
  const bytes = Uint8Array.from(atob(match[1].replace(/\s/g, "")), ch => ch.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", bytes, {name: "ECDSA", namedCurve: "P-256"}, false, ["sign"]);
  const header = base64url(encoder.encode(JSON.stringify({alg: "ES256", kid: env.APNS_KEY_ID})));
  const claims = base64url(encoder.encode(JSON.stringify({iss: env.APNS_TEAM_ID, iat: now})));
  const unsigned = header + "." + claims;
  const signature = await crypto.subtle.sign({name: "ECDSA", hash: "SHA-256"}, key, encoder.encode(unsigned));
  return unsigned + "." + base64url(signature);
}

export function providerToken(env, now) {
  const environment = env.APNS_ENVIRONMENT;
  const cachedProvider = cachedProviders.get(environment);
  if (cachedProvider &&
      cachedProvider.key === env.APNS_PRIVATE_KEY && cachedProvider.id === env.APNS_KEY_ID &&
      cachedProvider.team === env.APNS_TEAM_ID && now >= cachedProvider.issued &&
      now - cachedProvider.issued < refreshAfterSeconds) {
    return cachedProvider.token;
  }
  // Concurrent requests in one isolate share the same signing operation.
  const token = signProviderToken(env, now);
  cachedProviders.set(environment, {key: env.APNS_PRIVATE_KEY, id: env.APNS_KEY_ID,
    team: env.APNS_TEAM_ID, issued: now, token});
  token.catch(() => {
    if (cachedProviders.get(environment)?.token === token) cachedProviders.delete(environment);
  });
  return token;
}

// Only a destination already verified against the owner's grant can reach this function.
export function sendPush(destination, payload, pushType, expires, bearer, send) {
  const host = destination.environment === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
  return send("https://" + host + "/3/device/" + destination.token, {
    method: "POST",
    redirect: "manual",
    headers: {
      "authorization": "bearer " + bearer,
      "apns-topic": destination.topic,
      "apns-push-type": pushType,
      "apns-priority": pushType === "alert" ? "10" : "5",
      "apns-expiration": String(expires),
      "content-type": "application/json"
    },
    body: payload
  });
}
