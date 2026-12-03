// 🤖 Generates internal/e2ee/testdata/pq-vectors.json from web/static/crypto.js
// — the cross-platform contract for the hybrid (P-256 + ML-KEM-1024) key wrap
// (docs/pq-key-wrap.md). Every blob was produced by the code the browser runs;
// Go (internal/e2ee) and Swift (LChatCore) must open all of them, and
// test/pqwrap.test.mjs re-opens them in JS.
//
// A separate file from vectors.json on purpose: regenerating that one churns
// every blob (and Rastrillo pins its invites verbatim), and this one is shaped
// to move into a shared crypto testdata dir later without dragging the rest.
//
// Not part of `npm test` (vectors are committed). Regenerate only after a
// deliberate wire-format change — which, for a format other clients already
// read, means a NEW version byte, never an edit to v2:
//
//   node test/gen-pq-vectors.mjs   # then: go test ./internal/e2ee && npm test
//
// Randomness is fine here — the vectors carry their own keys.

import { writeFileSync } from "node:fs";
import {
  generateKey, generateUserKeypair, generatePqKeypair,
  wrapThreadKeyHybrid, sealForPubHybrid,
} from "../web/static/crypto.js";

const OUT = new URL("../internal/e2ee/testdata/pq-vectors.json", import.meta.url);

const vectors = {
  _format: "0x02 || ephPub(65) || kemCt(1568) || iv(12) || ct+tag; " +
    "key = HKDF-SHA256(kemSS || ecdhSS || ephPub || recipientEcPub, salt=\"\", info=\"lchat-hybrid-wrap-v2\"); " +
    "AAD = the 1634-byte header. ML-KEM-1024 private key = 64-byte FIPS 203 seed (d||z).",
  pqKeys: [],
  threadWraps: [],
  seals: [],
};

// Seed → public key pins: any implementation must derive the same 1568-byte
// encapsulation key from the same seed (catches a d/z swap or the expanded
// 3168-byte expanded secret-key form sneaking in).
for (let i = 0; i < 2; i++) {
  const kp = await generatePqKeypair();
  vectors.pqKeys.push({ seed: kp.privateKey, publicKey: kp.publicKey });
}

for (let i = 0; i < 3; i++) {
  const user = await generateUserKeypair();
  const pq = await generatePqKeypair();
  const threadKey = (await generateKey()).b64;
  vectors.threadWraps.push({
    privKey: user.privateKey,
    pubKey: user.publicKey,
    pqPriv: pq.privateKey,
    pqPub: pq.publicKey,
    threadKey,
    wrapped: await wrapThreadKeyHybrid(threadKey, user.publicKey, pq.publicKey),
  });
}

for (const obj of [{ token: "cap-abc123", exp: 1751500000 }, { note: "🤖 sealed unicode ✓" }]) {
  const user = await generateUserKeypair();
  const pq = await generatePqKeypair();
  vectors.seals.push({
    privKey: user.privateKey,
    pqPriv: pq.privateKey,
    plaintext: obj,
    sealed: await sealForPubHybrid(user.publicKey, pq.publicKey, obj),
  });
}

writeFileSync(OUT, JSON.stringify(vectors, null, 2) + "\n");
console.log("wrote", OUT.pathname);
