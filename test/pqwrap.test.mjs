// 🤖 Tests for the hybrid (P-256 + ML-KEM-1024) key wrap in web/static/crypto.js
// (docs/pq-key-wrap.md). Run in Node:  node test/pqwrap.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  generateKey,
  b64urlToBytes,
  bytesToB64url,
  generateUserKeypair,
  generatePqKeypair,
  pqPublicFromPrivate,
  wrapThreadKey,
  unwrapThreadKey,
  wrapThreadKeyHybrid,
  sealForPub,
  sealForPubHybrid,
  openSealed,
} from "../web/static/crypto.js";

const vectors = JSON.parse(readFileSync(new URL("../internal/e2ee/testdata/pq-vectors.json", import.meta.url)));

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.message));
    failures++;
  }
}

async function rejects(p) {
  let threw = false;
  try { await p; } catch { threw = true; }
  assert.ok(threw, "expected a rejection");
}

const user = await generateUserKeypair();
const pq = await generatePqKeypair();
const threadKey = (await generateKey()).b64;

await test("hybrid wrap round-trips and has the v2 shape", async () => {
  const wrapped = await wrapThreadKeyHybrid(threadKey, user.publicKey, pq.publicKey);
  const buf = b64urlToBytes(wrapped);
  assert.equal(buf[0], 0x02);
  assert.equal(buf.length, 1 + 65 + 1568 + 12 + 32 + 16);
  assert.equal(await unwrapThreadKey(wrapped, user.privateKey, pq.privateKey), threadKey);
});

await test("classic blobs still open, with or without a PQ key passed", async () => {
  const wrapped = await wrapThreadKey(threadKey, user.publicKey);
  assert.equal(b64urlToBytes(wrapped)[0], 0x04);
  assert.equal(await unwrapThreadKey(wrapped, user.privateKey), threadKey);
  assert.equal(await unwrapThreadKey(wrapped, user.privateKey, pq.privateKey), threadKey);
  const sealed = await sealForPub(user.publicKey, { a: 1 });
  assert.deepEqual(await openSealed(sealed, user.privateKey, pq.privateKey), { a: 1 });
});

await test("a hybrid blob without a PQ key fails with a clear reason", async () => {
  const wrapped = await wrapThreadKeyHybrid(threadKey, user.publicKey, pq.publicKey);
  await assert.rejects(unwrapThreadKey(wrapped, user.privateKey), /no post-quantum key/);
});

await test("the wrong ML-KEM key, or the wrong P-256 key, cannot open it", async () => {
  const wrapped = await wrapThreadKeyHybrid(threadKey, user.publicKey, pq.publicKey);
  const otherPq = await generatePqKeypair();
  const otherUser = await generateUserKeypair();
  await rejects(unwrapThreadKey(wrapped, user.privateKey, otherPq.privateKey));
  await rejects(unwrapThreadKey(wrapped, otherUser.privateKey, pq.privateKey));
});

await test("tampering with any header byte breaks it (ephPub, kemCt bound)", async () => {
  const buf = b64urlToBytes(await wrapThreadKeyHybrid(threadKey, user.publicKey, pq.publicKey));
  for (const at of [40, 500, 1150, buf.length - 1]) {
    const t = buf.slice();
    t[at] ^= 0x01;
    await rejects(unwrapThreadKey(bytesToB64url(t), user.privateKey, pq.privateKey));
  }
});

await test("negating the ephemeral point's Y no longer yields a second valid blob", async () => {
  const buf = b64urlToBytes(await wrapThreadKeyHybrid(threadKey, user.publicKey, pq.publicKey));
  const p = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn;
  let y = 0n;
  for (const b of buf.slice(34, 66)) y = (y << 8n) | BigInt(b);
  let ny = p - y;
  const t = buf.slice();
  for (let i = 65; i >= 34; i--) { t[i] = Number(ny & 0xffn); ny >>= 8n; }
  await rejects(unwrapThreadKey(bytesToB64url(t), user.privateKey, pq.privateKey));
});

await test("sealForPubHybrid round-trips JSON", async () => {
  const obj = { token: "cap-xyz", exp: 1751500000, note: "ünïcødé 🎉" };
  const sealed = await sealForPubHybrid(user.publicKey, pq.publicKey, obj);
  assert.deepEqual(await openSealed(sealed, user.privateKey, pq.privateKey), obj);
});

await test("vectors: seeds derive the pinned public keys", async () => {
  for (const v of vectors.pqKeys) assert.equal(await pqPublicFromPrivate(v.seed), v.publicKey);
});

await test("vectors: committed thread wraps open", async () => {
  for (const v of vectors.threadWraps) {
    assert.equal(await unwrapThreadKey(v.wrapped, v.privKey, v.pqPriv), v.threadKey);
  }
});

await test("vectors: committed seals open", async () => {
  for (const v of vectors.seals) {
    assert.deepEqual(await openSealed(v.sealed, v.privKey, v.pqPriv), v.plaintext);
  }
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
