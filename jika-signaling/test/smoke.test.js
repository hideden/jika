import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, stat, unlink, rmdir } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { spawn, execFile } from "node:child_process";
import { once } from "node:events";
import { promisify } from "node:util";

const run = (args, opts = {}) => promisify(execFile)(process.execPath, args, {
  timeout: 22_000, env: { ...process.env, JIKA_PASS: "" }, ...opts
});

for (const backend of ["cloudflare", "node"]) {
  test(backend + " | verify the standalone key generator and smoke command", { timeout: 30_000 }, async t => {
    const directory = await mkdtemp(join(tmpdir(), "jika-signaling-test-"));
    const key = join(directory, "test.pem");
    t.after(async () => {
      await unlink(key).catch(() => {});
      await rmdir(directory);
    });
    const { stdout } = await run(["tools/keys.js", "new", key]);
    const room = stdout.trim();
    assert.match(room, /^[A-Za-z0-9_-]{43}$/);
    if (process.platform !== "win32") assert.equal((await stat(key)).mode & 0o077, 0);
    await assert.rejects(run(["tools/keys.js", "new", key]), /EEXIST/);
    assert.equal((await run(["tools/keys.js", "public", key])).stdout, stdout);

    const child = spawn(process.execPath, ["test/loopback.js", backend, room], {
      stdio: ["pipe", "pipe", "inherit"]
    });
    const closed = once(child, "exit");
    t.after(() => { if (child.exitCode == null) child.kill(); });
    const server = await Promise.race([
      once(child.stdout, "data", { signal: AbortSignal.timeout(8000) }),
      closed.then(() => { throw new Error("Server stopped before opening"); })
    ]);
    const url = server[0].toString().trim();
    assert.match(url, /^ws:\/\/127\.0\.0\.1:\d+\/v1\/signal$/);
    const result = await run(["tools/smoke.js", url, key]);
    assert.match(result.stdout, /^OK /);
    const trickle = await run(["tools/smoke.js", url, key, "--trickle"]);
    assert.match(trickle.stdout, /^OK .*bidirectional Trickle ICE/);
    child.stdin.end();
    assert.equal((await closed)[0], 0);
  });
}
