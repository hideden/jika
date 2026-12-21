import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { Miniflare, convertV4MiniflareOptions } from "miniflare";

// Use the deployment template's compatibility date, migration and rate limits.
// Bind only to loopback and disable Miniflare's remote metadata fetch.
const template = JSON.parse(readFileSync(new URL("../wrangler.jsonc", import.meta.url), "utf8"));
const source = file => fileURLToPath(new URL("../" + file, import.meta.url));

export function localWorker(env, port = 0) {
  const durableObjects = {};
  for (const { name, class_name } of template.durable_objects.bindings) {
    durableObjects[name] = {
      className: class_name,
      useSQLite: template.migrations.some(m => m.new_sqlite_classes?.includes(class_name))
    };
  }
  return new Miniflare(convertV4MiniflareOptions({
    name: template.name,
    modules: [template.main, "src/room.js", "src/protocol.js"].map(file => ({
      type: "ESModule", path: source(file)
    })),
    compatibilityDate: template.compatibility_date, bindings: env, durableObjects,
    ratelimits: {
      ...Object.fromEntries(template.ratelimits.map(({ name, ...limit }) => [name, limit])),
      SOURCES: { namespace_id: "761421", simple: { limit: 120, period: 60 } }
    },
    host: "127.0.0.1", port, cf: false, logRequests: false
  }));
}
