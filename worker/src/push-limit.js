const encoder = new TextEncoder();

// Invitation notices and registered-device Offers reserve the same per-destination budget.
export async function limitPush(env, destination) {
  try {
    const target = [destination.environment, destination.topic, destination.token].join(":");
    const hash = await crypto.subtle.digest("SHA-256", encoder.encode("destination:" + target));
    const key = Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, "0")).join("");
    const {success} = await env.PUSH_DESTINATION_LIMIT.limit({key});
    if (success === true) return null;
    if (success === false) {
      return Response.json({error: "PushRateLimited"}, {
        status: 429, headers: {"Cache-Control": "no-store", "Retry-After": "60"}
      });
    }
  } catch {
    // An unavailable binding must not allow an uncounted push.
  }
  return Response.json({error: "GatewayConfiguration"}, {
    status: 503, headers: {"Cache-Control": "no-store"}
  });
}
