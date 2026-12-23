// 🤖 Tests for approve-from-device (approvals.js): the wire vector shared
// with native and the Go relay, the code derivation, the hand-over wrap and
// its sender check, and the two state machines' safety rules.
//   node home/test/approvals.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  commitFor, sasFor, sasFromDigest, formatSAS, spokenSAS, cleanLabel, newApprovalKeys,
  sealLabel, openLabel, wrapForNewDevice, openHandover, newDeviceStep, approverStep,
  approveDeviceName, approveCodeCaption, approverView, requesterCopy, pickNewer, pickWaiting,
  allowCounts, ALLOW_WAIT_MS,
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

// 🤖 Flow 7's words, the twins of native HomeApprovalCopy (ApprovalFlowTests).
await test("copy: the approver names apps by device and browsers by name", () => {
  assert.equal(approverView({ phase: "comparing", label: "Eleven on iPhone", code: "1" }).title, "Let this iPhone open your spaces?");
  assert.equal(approverView({ phase: "comparing", label: "Safari on Mac", code: "1" }).title, "Let Safari on Mac open your spaces?");
  assert.equal(approveDeviceName(""), "this device");
  assert.equal(approveDeviceName("Eleven on Mac", "That"), "That Mac");
  assert.equal(approveCodeCaption("Eleven on iPhone"), "The iPhone should show");
  assert.equal(approveCodeCaption("Safari on Mac"), "The Mac should show");
  assert.equal(approveCodeCaption("Firefox"), "The other device should show");
});

await test("copy: Allow exists only while comparing; no Review step", () => {
  for (const phase of ["idle", "contributing", "revealing", "approving", "done", "refused", "declined", "expired", "failed"]) {
    assert.equal(approverView({ phase, label: "Safari on Mac" }).go, "", phase);
  }
  assert.equal(approverView({ phase: "idle" }).no, "Not me");
  const c = approverView({ phase: "comparing", label: "Eleven on Mac" });
  assert.deepEqual([c.go, c.no, c.caption], ["Allow", "Not me", "The Mac should show"]);
  const gone = approverView({ phase: "expired" }), again = approverView({ phase: "expired", newer: { id: "2" } });
  assert.deepEqual([gone.note, gone.go, gone.no], ["", "", "Close"]);
  assert.deepEqual([again.title, again.note, again.go, again.no], [gone.title, "The device asked again.", "Show the new code", "Close"]);
  assert.equal(approverView({ phase: "done", label: "Eleven on iPhone" }).note, "That iPhone can open your spaces now.");
});

await test("copy: the new browser's heading and line follow the phase", () => {
  assert.equal(requesterCopy({ phase: "waiting" }).title, "Open Eleven on your other device");
  // Where approving happens: the app, or home's list of spaces (never a chat page).
  assert.equal(requesterCopy({ phase: "waiting" }, { home: "home.example" }).line,
    "Open the Eleven app, or go to home.example in a browser that already opens your spaces. Keep your list of spaces on screen there, not a chat, and it’ll ask about this browser.");
  assert.equal(requesterCopy({ phase: "comparing", confirmed: false }).title, "Same code on both?");
  assert.equal(requesterCopy({ phase: "comparing", confirmed: true }).title, "Now tap Allow on your other device");
  assert.equal(requesterCopy({ phase: "cancelled" }, { stopped: true }).line, "Stopped. Nothing was shared.");
  assert.equal(requesterCopy({ phase: "cancelled" }).line, "");
  assert.match(requesterCopy({ phase: "failed" }, { busy: true }).line, /^Too many tries/);
});

await test("copy: no em dashes, no passkey or backup words in the exchange", () => {
  const lines = [];
  for (const phase of ["idle", "contributing", "revealing", "comparing", "approving", "done", "refused", "declined", "expired", "failed"]) {
    lines.push(...Object.values(approverView({ phase, label: "Safari on Mac", code: "1" })));
  }
  for (const phase of ["idle", "waiting", "comparing", "claiming", "declined", "expired", "failed", "cancelled"]) {
    lines.push(...Object.values(requesterCopy({ phase }, { stopped: true })));
  }
  for (const l of lines) {
    assert.ok(!l.includes("—"), l);
    assert.ok(!/passkey|backup/i.test(l), l);
  }
});

await test("inbox: the newest waiting request is the one taken up", () => {
  const at = (id, created, state = "waiting") => ({ id, commit: "c-" + id, created, state });
  assert.deepEqual(pickWaiting([at("old", 100), at("new", 200), at("mid", 150)]), { id: "new", commit: "c-new" });
  // Same second: home's own order (newest first) stands.
  assert.equal(pickWaiting([at("b", 100), at("a", 100)]).id, "b");
  // One this device is already part-way through isn't waiting.
  assert.equal(pickWaiting([at("mine", 300, "contributed"), at("w", 100)]).id, "w");
  assert.equal(pickWaiting([]), null);
  assert.equal(pickWaiting(undefined), null);
  // Part-way through one: only what home lists ahead of it is newer.
  const list = [at("new", 100), at("mine", 100, "contributed"), at("old", 100)];
  assert.equal(pickNewer(list, "mine").id, "new");
  assert.equal(pickNewer(list.slice(1), "mine"), null, "an older leftover never takes over");
  assert.equal(pickNewer([at("new", 100), at("old", 90)], "gone").id, "new");
});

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

// 🤖 The focus half (Return and Space at the moment the code lands) needs a
// real browser: home/test/approve-view.browser.mjs.
await test("approver: Allow counts only once the code has been up for a moment", () => {
  assert.equal(ALLOW_WAIT_MS, 800);
  assert.equal(allowCounts(0, 5000), false, "no code shown yet");
  assert.equal(allowCounts(1000, 1000), false, "the instant it lands");
  assert.equal(allowCounts(1000, 1799), false);
  assert.equal(allowCounts(1000, 1800), true);
});

if (failures) {
  console.log("\n" + failures + " FAILED");
  process.exit(1);
}
console.log("\nALL PASSED");
