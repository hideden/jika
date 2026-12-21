// Private fixture for the macOS interoperability test. No calls to external services.
import { createServer } from "node:net";
import { once } from "node:events";
import { localWorker } from "./local-worker.js";
import { isKey } from "../src/protocol.js";
import { Room } from "../src/room.js";
import { createSignalingServer } from "../src/node.js";

const [, , backend, room, restartPort] = process.argv;
if (!["cloudflare", "node", "node-v1", "node-v1-host", "node-lose-answer", "node-lose-ice", "node-lose-ack-v1"].includes(backend) || !room?.split(",").every(isKey)) throw new Error("Expected backend and authorized rooms");
const host = "127.0.0.1";
const probe = createServer().listen(restartPort ? Number(restartPort) : 0, host);
await once(probe, "listening");
const { port } = probe.address();
await new Promise(resolve => probe.close(resolve));
const url = "ws://" + host + ":" + port + "/v1/signal";
const env = { SIGNAL_URL: url, JIKA_ROOMS: room };
let stop;
if (backend.startsWith("node")) {
  const server = createSignalingServer(env);
  // The original implementation ignores the capability header and returns
  // an ordinary v1 challenge to both endpoints.
  if (backend === "node-v1" || backend === "node-lose-ack-v1") server.prependListener("upgrade", req => { delete req.headers["x-jika-trickle"]; });
  // Test-only faults. Keep authentication intact, then model a listener
  // without the extension or a lost response after a successful ACK.
  if (backend === "node-v1-host") {
    const message = Room.prototype.message;
    Room.prototype.message = async function (socket, raw) {
      await message.call(this, socket, raw);
      const state = this.sockets.get(socket);
      if (state?.role === "host" && state.trickle) this.sockets.set(socket, { ...state, trickle: false });
    };
  }
  if (["node-lose-answer", "node-lose-ice", "node-lose-ack-v1"].includes(backend)) {
    // Dropping the ACK also drops every subsequent reply for that exchange.
    const lost = backend === "node-lose-answer" ? "answer" : backend === "node-lose-ice" ? "ice" : "ack";
    const reply = Room.prototype.reply;
    let dropped;
    Room.prototype.reply = function (socket, state, frame) {
      if (frame.op === lost && !dropped) dropped = frame.id;
      if (frame.id !== dropped) return reply.call(this, socket, state, frame);
    };
  }
  server.listen(port, host);
  await once(server, "listening");
  stop = () => server.close();
} else {
  const mf = localWorker(env, port);
  await mf.ready;
  stop = () => mf.dispose();
}
console.log(url);
process.stdin.resume();
process.stdin.once("end", async () => { await stop(); process.exit(0); });
setTimeout(() => process.exit(1), 150_000).unref();
