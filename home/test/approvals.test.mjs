// 🤖 Tests for approve-from-device (approvals.js): the wire vector shared
// with native and the Go relay, the code derivation, the hand-over wrap and
// its sender check, and the two state machines' safety rules.
//   node home/test/approvals.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  commitFor, sasFor, sasFromDigest, formatSAS, spokenSAS, cleanLabel, newApprovalKeys,
  sealLabel, openLabel, wrapForNewDevice, openHandover, newDeviceStep, approverStep,
} from "../web/static/approvals.js";
import { b64urlToBytes, importDEK, exportDEK, generateDEK, wrapToPublicKey } from "../web/static/crypto.js";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.stack || e));
    failures++;
  }
}

const vec = JSON.parse(readFileSync(new URL("./approve.vectors.json", import.meta.url), "utf8"));
const f = vec.fixture;
const EC = { name: "ECDH", namedCurve: "P-256" };
const priv = (pkcs8) => crypto.subtle.importKey("pkcs8", b64urlToBytes(pkcs8), EC, false, ["deriveBits"]);

await test("vector: commitment and code", async () => {
  assert.equal(await commitFor(f.pubN, f.nonceN), f.commit);
  assert.equal(await sasFor(f.pubN, f.nonceN, f.pubA, f.nonceA), f.code);
  assert.match(f.code, /^\d{6}$/);
});

await test("vector: digest → code, including the wrap-around edges", () => {
  for (const row of vec.digestToCode) {
    const d = Uint8Array.from(row.digestHead.match(/../g).map((h) => parseInt(h, 16)));
    assert.equal(sasFromDigest(d), row.code, row.digestHead);
  }
});

await test("vector: the approver opens the sealed name; the new device opens the wrap", async () => {
  assert.equal(await openLabel(f.sealedLabel, await priv(f.privAPkcs8)), f.label);
  const dek = await openHandover(f.wrap, await priv(f.privNPkcs8), f.pubA);
  assert.equal(await exportDEK(dek), f.dekRaw);
});

await test("the new device refuses a wrap that isn't from the pubA its code covered", async () => {
  const privN = await priv(f.privNPkcs8);
  // An ordinary ECIES wrap to pubN (random ephemeral — what a relay could make).
  const forged = await wrapToPublicKey(f.dekRaw, f.pubN);
  await assert.rejects(openHandover(forged, privN, f.pubA), /not from the approving device/);
  // A relay's own approval key, even with a proper wrapFromKey, fails the check.
  const relay = await newApprovalKeys();
  const relayWrap = await wrapForNewDevice(await generateDEK(), f.pubN, relay);
  await assert.rejects(openHandover(relayWrap, privN, f.pubA), /not from the approving device/);
});

await test("any change to any input changes the code (and the commitment)", async () => {
  const other = await newApprovalKeys();
  assert.notEqual(await sasFor(other.pub, f.nonceN, f.pubA, f.nonceA), f.code);
  assert.notEqual(await sasFor(f.pubN, f.nonceN, other.pub, f.nonceA), f.code);
  assert.notEqual(await sasFor(f.pubN, other.nonce, f.pubA, f.nonceA), f.code);
  assert.notEqual(await sasFor(f.pubN, f.nonceN, f.pubA, other.nonce), f.code);
  assert.notEqual(await commitFor(other.pub, f.nonceN), f.commit);
});

await test("a full exchange with fresh non-extractable keys round-trips the DEK", async () => {
  const n = await newApprovalKeys();
  const a = await newApprovalKeys();
  assert.equal(n.priv.extractable, false);
  const commit = await commitFor(n.pub, n.nonce);
  // (relay carries: commit → A; pubA/nonceA → N; pubN/nonceN/label → A)
  assert.equal(await commitFor(n.pub, n.nonce), commit, "A verifies the reveal against the pinned commit");
  assert.equal(await sasFor(n.pub, n.nonce, a.pub, a.nonce), await sasFor(n.pub, n.nonce, a.pub, a.nonce));
  const label = await sealLabel("Firefox on Linux", a.pub);
  assert.equal(await openLabel(label, a.priv), "Firefox on Linux");
  const dek = await generateDEK();
  const wrap = await wrapForNewDevice(dek, n.pub, a);
  assert.equal(await exportDEK(await openHandover(wrap, n.priv, a.pub)), await exportDEK(dek));
});

await test("code display: grouped and spoken digit by digit", () => {
  assert.equal(formatSAS("012345"), "012 345");
  assert.equal(spokenSAS("012345"), "Code 0 1 2 3 4 5");
});

await test("cleanLabel strips controls/bidi, caps length, never empty", async () => {
  assert.equal(cleanLabel("Safari\u202e on Mac\n"), "Safari on Mac");
  assert.equal(cleanLabel(""), "A browser");
  assert.equal(cleanLabel("x".repeat(100)).length, 60);
  assert.equal(await openLabel("garbage", (await newApprovalKeys()).priv), "A browser");
});

// ---- state machines ----

const run = (step, start, events) => events.reduce(step, start);

await test("new device: claims only after BOTH the person's match AND the approval", () => {
  const base = run(newDeviceStep, { phase: "idle" }, [
    { type: "opened", id: "r1" },
    { type: "contributed", pubA: "A", nonceA: "n", code: "123456" },
  ]);
  assert.equal(base.phase, "comparing");
  // Approval arriving first never claims on its own.
  const approvedOnly = newDeviceStep(base, { type: "approved" });
  assert.equal(approvedOnly.phase, "comparing");
  assert.equal(newDeviceStep(approvedOnly, { type: "confirmed" }).phase, "claiming");
  // The person's match first, then the approval.
  const confirmedOnly = newDeviceStep(base, { type: "confirmed" });
  assert.equal(confirmedOnly.phase, "comparing");
  assert.equal(newDeviceStep(confirmedOnly, { type: "approved" }).phase, "claiming");
  assert.equal(run(newDeviceStep, confirmedOnly, [{ type: "approved" }, { type: "claimed" }]).phase, "done");
});

await test("new device: out-of-order and terminal events are inert", () => {
  const idle = { phase: "idle" };
  assert.equal(newDeviceStep(idle, { type: "approved" }).phase, "idle");
  assert.equal(newDeviceStep(idle, { type: "confirmed" }).phase, "idle");
  assert.equal(newDeviceStep(idle, { type: "claimed" }).phase, "idle");
  const waiting = newDeviceStep(idle, { type: "opened", id: "r" });
  assert.equal(newDeviceStep(waiting, { type: "confirmed" }).phase, "waiting", "nothing to confirm before a code exists");
  const declined = newDeviceStep(waiting, { type: "declined" });
  assert.equal(declined.phase, "declined");
  assert.equal(newDeviceStep(declined, { type: "contributed", pubA: "x", nonceA: "y", code: "1" }).phase, "declined");
  assert.equal(newDeviceStep(declined, { type: "restart" }).phase, "idle");
});

await test("approver: Approve exists only after the reveal matched the pinned commit", () => {
  const revealing = run(approverStep, { phase: "idle" }, [
    { type: "review", id: "r1", commit: "C" },
    { type: "contributed" },
  ]);
  assert.equal(revealing.phase, "revealing");
  assert.equal(approverStep(revealing, { type: "approve" }).phase, "revealing", "no approving before a verified code");
  const refused = approverStep(revealing, { type: "revealed", commitOK: false });
  assert.equal(refused.phase, "refused");
  assert.equal(approverStep(refused, { type: "approve" }).phase, "refused");
  assert.equal(approverStep(refused, { type: "declined" }).phase, "declined");
  const ok = approverStep(revealing, { type: "revealed", commitOK: true, code: "123456", label: "Safari on Mac", pubN: "N" });
  assert.equal(ok.phase, "comparing");
  assert.equal(run(approverStep, ok, [{ type: "approve" }, { type: "approved" }]).phase, "done");
  assert.equal(approverStep({ phase: "idle" }, { type: "revealed", commitOK: true }).phase, "idle");
});

if (failures) {
  console.log("\n" + failures + " FAILED");
  process.exit(1);
}
console.log("\nALL PASSED");
