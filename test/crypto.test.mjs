// Tests for the browser crypto module, run in Node (Node 22 has Web Crypto).
//   node test/crypto.test.mjs
import assert from "node:assert/strict";
import {
  generateKey,
  importKey,
  encrypt,
  decrypt,
  b64urlToBytes,
  bytesToB64url,
} from "../web/static/crypto.js";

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

await test("encrypt → decrypt round-trips (incl. unicode)", async () => {
  const { key } = await generateKey();
  const msg = { name: "Sophie", text: "héllo 🌍", ts: 1234567890 };
  const out = await decrypt(key, await encrypt(key, msg));
  assert.deepEqual(out, msg);
});

await test("a different key cannot decrypt", async () => {
  const { key } = await generateKey();
  const { key: other } = await generateKey();
  const blob = await encrypt(key, { text: "secret" });
  await assert.rejects(() => decrypt(other, blob));
});

await test("ciphertext is not plaintext", async () => {
  const { key } = await generateKey();
  const blob = await encrypt(key, { text: "hello world" });
  assert.ok(!blob.includes("hello"), "blob must not contain plaintext");
});

await test("each encryption uses a fresh IV (different ciphertext)", async () => {
  const { key } = await generateKey();
  const a = await encrypt(key, { text: "same" });
  const b = await encrypt(key, { text: "same" });
  assert.notEqual(a, b);
});

await test("b64url is URL-safe and round-trips", async () => {
  const bytes = new Uint8Array([0, 1, 2, 250, 251, 255, 62, 63]);
  const s = bytesToB64url(bytes);
  assert.ok(!/[+/=]/.test(s), "must not contain + / =");
  assert.deepEqual(Array.from(b64urlToBytes(s)), Array.from(bytes));
});

await test("two clients sharing the exported key interoperate", async () => {
  const { b64 } = await generateKey();
  const sender = await importKey(b64);
  const receiver = await importKey(b64);
  const out = await decrypt(receiver, await encrypt(sender, { text: "shared" }));
  assert.equal(out.text, "shared");
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
