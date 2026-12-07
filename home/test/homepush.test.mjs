// 🤖 Tests for the web's approval-push helpers (homepush.js) and the
// service worker's fixed words (home-sw.js).
//   node home/test/homepush.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pushBody, vapidKeyBytes, pushState, needsRefresh, REFRESH_MS } from "../web/static/homepush.js";

let failures = 0;
function test(name, fn) {
  try {
    fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.stack || e));
    failures++;
  }
}

test("pushBody takes exactly the endpoint and its two keys", () => {
  assert.deepEqual(
    pushBody({ endpoint: "https://fcm.googleapis.com/x", expirationTime: null, keys: { p256dh: "P", auth: "A" } }),
    { kind: "web", endpoint: "https://fcm.googleapis.com/x", p256dh: "P", auth: "A" });
  assert.equal(pushBody(null), null);
  assert.equal(pushBody({ endpoint: "https://x" }), null);
  assert.equal(pushBody({ endpoint: 5, keys: { p256dh: "P", auth: "A" } }), null);
});

test("vapidKeyBytes decodes base64url (no padding)", () => {
  const raw = new Uint8Array(65).map((_, i) => (i * 7) & 255);
  const b64 = Buffer.from(raw).toString("base64url");
  assert.deepEqual([...vapidKeyBytes(b64)], [...raw]);
});

test("pushState: what the Your devices row shows", () => {
  const base = { supported: true, offered: true, permission: "default", subscribed: false };
  assert.equal(pushState(base), "off");
  assert.equal(pushState({ ...base, supported: false }), "unsupported");
  assert.equal(pushState({ ...base, offered: false }), "unsupported");
  assert.equal(pushState({ ...base, permission: "denied" }), "blocked");
  assert.equal(pushState({ ...base, permission: "granted", subscribed: true }), "on");
  // Subscribed but permission since revoked: off (turning on asks again).
  assert.equal(pushState({ ...base, permission: "default", subscribed: true }), "off");
});

test("needsRefresh: at most daily", () => {
  const now = 1_000_000_000_000;
  assert.equal(needsRefresh(0, now), true);
  assert.equal(needsRefresh(now - REFRESH_MS + 1, now), false);
  assert.equal(needsRefresh(now - REFRESH_MS, now), true);
});

test("the service worker's words are fixed, generic, and never read from the push", () => {
  const sw = readFileSync(new URL("../web/static/home-sw.js", import.meta.url), "utf8");
  assert.match(sw, /A device wants to open your spaces/);
  assert.doesNotMatch(sw, /event\.data/, "the push payload must not drive what's shown");
  assert.doesNotMatch(sw.toLowerCase(), /passkey|backup/);
});

if (failures) {
  console.log(`\n${failures} failure(s)`);
  process.exit(1);
}
console.log("\nall homepush tests passed");
