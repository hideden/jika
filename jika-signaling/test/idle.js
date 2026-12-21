// Longer real-time test. Run separately with npm run test:idle.
import { test } from "node:test";
import assert from "node:assert/strict";
import { setTimeout as delay } from "node:timers/promises";
import { startTransport, fixture, keypair, signed } from "./transport.js";

for (const backend of ["cloudflare", "node"]) {
  test(backend + " | timeout callers and accept a new exchange after idle", { timeout: 65_000, concurrency: true }, async t => {
    const mac = keypair(), caller = keypair();
    const connect = await startTransport(t, backend, [mac.key]);
    const host = await connect(mac.key);
    const hello = await host.next();
    host.send(signed(mac, mac.key, hello.nonce, { op: "listen", peers: [caller.key] }));
    assert.deepEqual(await host.next(), { op: "ready" });

    async function call() {
      const socket = await connect(mac.key);
      const { nonce } = await socket.next();
      socket.send(signed(caller, mac.key, nonce, { op: "offer", key: caller.key, signal: fixture() }));
      assert.equal((await host.next()).id, nonce);
      return { socket, nonce };
    }
    const unfinished = await connect(mac.key);
    assert.equal((await unfinished.next()).op, "challenge");
    const first = await call();
    await delay(34_000);
    assert.deepEqual(await unfinished.next(), { op: "expired" });
    // An unresponsive client may still be awaiting the TCP close at a proxy.
    if (unfinished.ws.readyState === 1) unfinished.ws.close();
    assert.deepEqual(await first.socket.next(), { op: "expired" });
    assert.deepEqual(await first.socket.next(), { close: 4008 });
    await delay(12_000);
    host.send({ op: "answer", id: first.nonce, signal: fixture() });
    const second = await call();
    const response = { op: "answer", id: second.nonce, signal: fixture() };
    host.send(response);
    assert.deepEqual(await second.socket.next(), response);
    assert.deepEqual(await second.socket.next(), { close: 1000 });
  });
}
