import { createPrivateKey, createPublicKey, generateKeyPairSync, sign } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { passBytes, settings } from "../src/protocol.js";

export function publicId(key) {
  if (key.asymmetricKeyType !== "ed25519") throw new Error("Expected Ed25519");
  return createPublicKey(key).export({ format: "jwk" }).x;
}

export function createKey(file) {
  const { privateKey } = generateKeyPairSync("ed25519");
  writeFileSync(file, privateKey.export({ format: "pem", type: "pkcs8" }), { mode: 0o600, flag: "wx" });
  return publicId(privateKey);
}

export function issue(privateKey, url, room, days) {
  const issuer = publicId(privateKey);
  const config = settings({ SIGNAL_URL: url, JIKA_ROOMS: room });
  if (config.rooms.size !== 1 || !config.rooms.has(room) || issuer === room ||
      !Number.isSafeInteger(days) || days < 1 || days > 365) {
    throw new Error("One room, a separate issuer key and 1–365 days required");
  }
  const expiry = Math.floor(Date.now() / 1000) + 86400 * days;
  return expiry + "." + sign(null, passBytes(url, room, expiry), privateKey).toString("base64url");
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const [, , command, file, url, room, days] = process.argv;
  if (command === "new" && file && !url) console.log(createKey(file));
  else if (command === "public" && file && !url) console.log(publicId(createPrivateKey(readFileSync(file))));
  else if (command === "issue" && file && url && room && days) {
    console.log(issue(createPrivateKey(readFileSync(file)), url, room, Number(days)));
  } else {
    console.error("node tools/keys.js new FILE | public FILE | issue ISSUER_FILE SIGNAL_URL ROOM DAYS");
    process.exitCode = 1;
  }
}
