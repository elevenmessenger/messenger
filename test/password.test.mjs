// 🤖 The password-wrapped credential blob (crypto.js): round trip, wrong
// password fails closed, and the blob leaks nothing recognisable — this is
// the whole security story of /api/signin/password, so pin it.
import test from "node:test";
import assert from "node:assert/strict";
import { wrapWithPassword, openWithPassword, b64urlToBytes } from "../web/static/crypto.js";

const creds = { token: "tok_abc123", priv: "MIGHAgEA-fake-pkcs8" };

test("wrap → open round-trips the credentials", async () => {
  const wrapped = await wrapWithPassword("correct horse battery staple", creds);
  const opened = await openWithPassword("correct horse battery staple", wrapped);
  assert.deepEqual(opened, creds);
});

test("a wrong password fails the GCM tag, not returns garbage", async () => {
  const wrapped = await wrapWithPassword("correct horse battery staple", creds);
  await assert.rejects(() => openWithPassword("correct horse battery staplE", wrapped));
});

test("two wraps of the same secret share nothing (fresh salt + iv)", async () => {
  const a = await wrapWithPassword("pw", creds);
  const b = await wrapWithPassword("pw", creds);
  assert.notEqual(a, b);
  const [ba, bb] = [b64urlToBytes(a), b64urlToBytes(b)];
  assert.notDeepEqual(ba.slice(0, 16), bb.slice(0, 16), "salts must differ");
  // And the plaintext token must not appear in the blob.
  assert.ok(!a.includes("tok_abc123"));
});
