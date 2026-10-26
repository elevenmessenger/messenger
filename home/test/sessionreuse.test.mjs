// Tests for the enrolment live-session fast-path decision (#1378), run in
// Node. Same harness style as home/test/serverlist.test.mjs.
//   node home/test/sessionreuse.test.mjs
import assert from "node:assert/strict";
import { reuseCandidate, PENDING_KEYS_KEY, pendingKeysRecord, pendingKeysFor, liveToken } from "../web/static/sessionreuse.js";

const store = (entries) => ({ getItem: (k) => (k in entries ? entries[k] : null) });

let pass = 0;
function test(name, fn) {
  fn();
  pass++;
  console.log("PASS ", name);
}

test("both halves present → candidate with token + dek", () => {
  assert.deepEqual(
    reuseCandidate(store({ home_token: "tok", home_dek: "dek64" })),
    { token: "tok", dek: "dek64" },
  );
});

test("either half missing → null (ceremony path)", () => {
  assert.equal(reuseCandidate(store({ home_token: "tok" })), null, "no DEK — a persisted token alone never skips the ceremony");
  assert.equal(reuseCandidate(store({ home_dek: "dek64" })), null, "no token");
  assert.equal(reuseCandidate(store({})), null, "cold tab");
  assert.equal(reuseCandidate(store({ home_token: "", home_dek: "" })), null, "empty strings are absent");
});

test("throwing or absent storage → null, never a crash", () => {
  assert.equal(reuseCandidate({ getItem: () => { throw new Error("denied"); } }), null);
  assert.equal(reuseCandidate(null), null);
});

// 🤖 The parked first key (sign-in-first join): usable only as a pair with
// the DEK it was parked beside, and only when well-formed.
test("pendingKeysFor: pinned to its DEK, well-formed maps only", () => {
  const keys = { cred1: "wrappedA" };
  const rec = pendingKeysRecord("dek64", keys);
  assert.deepEqual(pendingKeysFor(store({ [PENDING_KEYS_KEY]: rec }), "dek64"), keys);
  assert.equal(pendingKeysFor(store({ [PENDING_KEYS_KEY]: rec }), "otherDek"), null, "stale park from another sign-in");
  assert.equal(pendingKeysFor(store({ [PENDING_KEYS_KEY]: rec }), ""), null);
  assert.equal(pendingKeysFor(store({}), "dek64"), null);
  assert.equal(pendingKeysFor(store({ [PENDING_KEYS_KEY]: "junk" }), "dek64"), null);
  for (const bad of [{}, [], { a: 1 }, { "": "w" }, null]) {
    assert.equal(pendingKeysFor(store({ [PENDING_KEYS_KEY]: pendingKeysRecord("dek64", bad) }), "dek64"), null);
  }
  const many = Object.fromEntries(Array.from({ length: 9 }, (_, i) => ["c" + i, "w"]));
  assert.equal(pendingKeysFor(store({ [PENDING_KEYS_KEY]: pendingKeysRecord("dek64", many) }), "dek64"), null);
  assert.equal(pendingKeysFor({ getItem: () => { throw new Error("denied"); } }, "dek64"), null);
});

// 🤖 liveToken: the token half for the device-key fast path — this tab's,
// else the persisted stay-signed-in one while it's inside its window.
test("liveToken prefers the tab, then a live persisted session", () => {
  const now = 1_000_000;
  const persisted = (token, exp) => store({ home_session: JSON.stringify({ token, method: "apple" }), home_session_expires: String(exp) });
  assert.equal(liveToken(store({ home_token: "tab" }), persisted("disk", now + 1), now), "tab");
  assert.equal(liveToken(store({}), persisted("disk", now + 1), now), "disk");
  assert.equal(liveToken(store({}), persisted("disk", now - 1), now), "", "expired");
  assert.equal(liveToken(store({}), store({ home_session: "{not json", home_session_expires: String(now + 1) }), now), "");
  assert.equal(liveToken(store({}), store({}), now), "");
  assert.equal(liveToken(null, null, now), "");
  assert.equal(liveToken({ getItem: () => { throw new Error("denied"); } }, persisted("disk", now + 1), now), "disk");
});

console.log("\nALL PASSED (" + pass + ")");
