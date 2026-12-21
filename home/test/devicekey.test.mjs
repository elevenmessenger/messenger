// 🤖 Tests for the device-held key (devicekey.js) — the pure keys-map
// helpers, the ECIES device wrap, the DEK check, and the shared vector file
// the native suite reads too (home/test/vault-keys.vectors.json).
//   node home/test/devicekey.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  DEVICE_PREFIX, MAX_DEVICE_WRAPS, validDeviceId, deviceKeyName, keyEntryKind, deviceIdOf, newDeviceId,
  deviceLabel, unlockCount, hasWayInBeyondDevices, strandsVault, deviceWrapCount, listUnlockDevices, pruneDeviceMeta, mergeDeviceMeta,
  withDeviceWrap, withoutDevice, wrapDEKForDevice, unwrapDEKForDevice, dekCheck, withCheck, MAX_CHECKS,
  generateDeviceKeypair, deviceEntryOf, unlockWithDevice, trustsDEK,
} from "../web/static/devicekey.js";
import {
  b64urlToBytes, generateDEK, exportDEK, importDEK, sealBlob, unpackBlob, openBlob, rekeyEnvelope,
  wrapToPublicKey, unwrapWithPrivateKey, senderPubOf, bytesToB64url,
} from "../web/static/crypto.js";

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

const vec = JSON.parse(readFileSync(new URL("./vault-keys.vectors.json", import.meta.url), "utf8"));

await test("vector: every classify row matches keyEntryKind/deviceIdOf", () => {
  assert.equal(vec.prefix, DEVICE_PREFIX);
  for (const row of vec.classify) {
    assert.equal(keyEntryKind(row.name), row.kind, row.name);
    assert.equal(deviceIdOf(row.name), row.id || "", row.name);
  }
});

await test("device names can't collide with passkey credential ids", () => {
  // A base64url credential id has no "/", so the device namespace is disjoint.
  const id = newDeviceId();
  assert.ok(validDeviceId(id), id);
  assert.equal(keyEntryKind(deviceKeyName(id)), "device");
  assert.equal(keyEntryKind(id), "passkey", "a bare id reads as a credential id — the prefix is what makes it a device");
  assert.throws(() => deviceKeyName("nope"), /bad device id/);
});

await test("vector: the fixture device key unwraps the fixture wrap to the DEK", async () => {
  const f = vec.fixture;
  const priv = await crypto.subtle.importKey("pkcs8", b64urlToBytes(f.devicePrivPkcs8),
    { name: "ECDH", namedCurve: "P-256" }, false, ["deriveBits"]);
  const dek = await unwrapDEKForDevice(f.deviceWrap, priv);
  assert.equal(await exportDEK(dek), f.dekRaw);
  assert.equal(await dekCheck(dek), f.dekCheck);
});

await test("vector: the envelope opens, and its header round-trips every entry", async () => {
  const f = vec.fixture;
  const bytes = b64urlToBytes(f.envelope);
  const { keys } = unpackBlob(bytes);
  assert.deepEqual(keys, f.keys);
  const { obj } = await openBlob(bytes, await importDEK(f.dekRaw));
  assert.deepEqual(obj, f.obj, "object fields a reader doesn't know survive (futureField)");
  // A header-only rewrite keeps the body byte-identical and every other entry.
  const next = { ...keys };
  delete next["future/kind"];
  const rekeyed = rekeyEnvelope(bytes, next);
  assert.deepEqual(unpackBlob(rekeyed).keys, next);
  assert.deepEqual(unpackBlob(rekeyed).body, unpackBlob(bytes).body);
  assert.deepEqual((await openBlob(rekeyed, await importDEK(f.dekRaw))).obj, f.obj);
});

await test("wrap → unwrap round-trips with a NON-extractable device key", async () => {
  const { priv, pub } = await generateDeviceKeypair();
  assert.equal(priv.extractable, false, "the private half must never be exportable");
  await assert.rejects(crypto.subtle.exportKey("pkcs8", priv));
  const dek = await generateDEK();
  const wrap = await wrapDEKForDevice(dek, pub);
  assert.equal(b64urlToBytes(wrap).length, 65 + 12 + 32 + 16, "ephPub || iv || ct(32) || tag");
  assert.equal(await exportDEK(await unwrapDEKForDevice(wrap, priv)), await exportDEK(dek));
});

await test("a wrap for another device fails to unwrap", async () => {
  const a = await generateDeviceKeypair();
  const b = await generateDeviceKeypair();
  const wrap = await wrapDEKForDevice(await generateDEK(), a.pub);
  await assert.rejects(unwrapDEKForDevice(wrap, b.priv));
});

await test("unwrapWithPrivateKey / senderPubOf mirror wrapToPublicKey", async () => {
  const kp = await generateDeviceKeypair();
  const msg = bytesToB64url(new TextEncoder().encode("hello"));
  const wrap = await wrapToPublicKey(msg, kp.pub);
  const out = await unwrapWithPrivateKey(wrap, kp.priv);
  assert.equal(new TextDecoder().decode(out), "hello");
  assert.equal(b64urlToBytes(senderPubOf(wrap)).length, 65);
  await assert.rejects(unwrapWithPrivateKey("AAAA", kp.priv), /too short/);
});

await test("unlockWithDevice refuses a DEK this device never trusted (substitution)", async () => {
  const { priv, pub } = await generateDeviceKeypair();
  const rec = { id: newDeviceId(), priv, pub, checks: [] };
  const real = await generateDEK();
  const keys = { [DEVICE_PREFIX + rec.id]: await wrapDEKForDevice(real, pub) };
  assert.equal(await unlockWithDevice(keys, rec), null, "untrusted DEK — stays sealed");
  rec.checks = withCheck(rec.checks, await dekCheck(real));
  const got = await unlockWithDevice(keys, rec);
  assert.equal(await exportDEK(got), await exportDEK(real));
  // Someone who knows the device's public key wraps a DEK of their choosing:
  const forged = { [DEVICE_PREFIX + rec.id]: await wrapDEKForDevice(await generateDEK(), pub) };
  assert.equal(await unlockWithDevice(forged, rec), null, "a forged wrap is refused");
  assert.equal(await trustsDEK(null, real), false);
  assert.equal(await unlockWithDevice({}, rec), null, "no entry → null");
});

await test("withCheck keeps the newest few, deduped", () => {
  let c = [];
  for (const x of ["a", "b", "a", "c", "d", "e"]) c = withCheck(c, x);
  assert.deepEqual(c, ["e", "d", "c", "a"].slice(0, MAX_CHECKS));
});

await test("deviceLabel names common browsers", () => {
  const cases = [
    ["Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", 0, "Safari on Mac"],
    ["Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", 5, "Safari on iPad"],
    ["Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", 5, "Safari on iPhone"],
    ["Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36", 0, "Chrome on Windows"],
    ["Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0", 0, "Edge on Windows"],
    ["Mozilla/5.0 (X11; Linux x86_64; rv:131.0) Gecko/20100101 Firefox/131.0", 0, "Firefox on Linux"],
    ["Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Mobile Safari/537.36", 0, "Chrome on Android"],
    ["", 0, "A browser"],
  ];
  for (const [ua, touch, want] of cases) assert.equal(deviceLabel(ua, { maxTouchPoints: touch }), want, ua);
});

await test("listUnlockDevices: keys are the source of truth, meta only names", () => {
  const a = newDeviceId(), b = newDeviceId(), gone = newDeviceId();
  const keys = { [DEVICE_PREFIX + a]: "w1", [DEVICE_PREFIX + b]: "w2", "cred-1": "p", "future/x": "y" };
  const obj = { devices: { [a]: { label: "Safari on Mac", added: 2 }, [gone]: { label: "Old", added: 1 } } };
  const rows = listUnlockDevices(obj, keys, b);
  assert.deepEqual(rows.map((r) => [r.id, r.label, r.current]), [[b, "A browser", true], [a, "Safari on Mac", false]]);
  assert.equal(unlockCount(keys), 4);
  assert.equal(deviceWrapCount(keys), 2);
});

await test("unlockCount ignores a removed passkey's leftover wrap once the live list is known", () => {
  const a = newDeviceId();
  const keys = { [DEVICE_PREFIX + a]: "w1", "cred-1": "p1", "cred-gone": "p2", "future/x": "y" };
  assert.equal(unlockCount(keys), 4, "unknown live list: count every entry");
  assert.equal(unlockCount(keys, ["cred-1"]), 3, "the removed passkey's wrap opens nothing");
  assert.equal(unlockCount(keys, []), 2, "devices and unknown kinds always count");
  assert.equal(unlockCount({ "cred-gone": "p" }, []), 0, "a list held only by a removed passkey is stranded");
});

await test("hasWayInBeyondDevices: only a phrase, a live passkey or an unknown kind counts", () => {
  const a = DEVICE_PREFIX + newDeviceId(), b = DEVICE_PREFIX + newDeviceId();
  assert.equal(hasWayInBeyondDevices({}), false, "empty");
  assert.equal(hasWayInBeyondDevices({ [a]: "w1", [b]: "w2" }), false, "two devices are still devices only");
  assert.equal(hasWayInBeyondDevices({ [a]: "w1", "phrase/v1": "x" }), true, "a phrase");
  assert.equal(hasWayInBeyondDevices({ [a]: "w1", "cred-1": "p" }), true, "a passkey, live list unknown");
  assert.equal(hasWayInBeyondDevices({ [a]: "w1", "cred-1": "p" }, ["cred-1"]), true, "a live passkey");
  assert.equal(hasWayInBeyondDevices({ [a]: "w1", "cred-gone": "p" }, []), false, "a removed passkey's leftover");
  assert.equal(hasWayInBeyondDevices({ [a]: "w1", "future/x": "y" }, []), true, "a newer build's way in");
});

await test("strandsVault: removing the last thing that can unlock is refused", () => {
  const d = DEVICE_PREFIX + newDeviceId();
  assert.equal(strandsVault({ "cred-1": "p" }, "cred-1", ["cred-1"]), true, "sole passkey");
  assert.equal(strandsVault({ "cred-1": "p", [d]: "w" }, "cred-1", ["cred-1"]), false, "a browser key still opens it");
  assert.equal(strandsVault({ "cred-1": "p", "cred-2": "q" }, "cred-1", ["cred-1", "cred-2"]), false, "another passkey still opens it");
  assert.equal(strandsVault({ "cred-1": "p", "cred-gone": "q" }, "cred-1", ["cred-1"]), true, "a removed passkey's leftover doesn't count");
  assert.equal(strandsVault({ "cred-1": "p", "cred-gone": "q" }, "cred-1", null), false, "unknown live list: every entry counts");
  assert.equal(strandsVault({ "cred-2": "q" }, "cred-1", ["cred-1"]), false, "a passkey with no wrap strands nothing");
});

await test("withDeviceWrap / withoutDevice are pure and prune labels", () => {
  const id = newDeviceId();
  const base = { obj: { v: 1, servers: [] }, keys: { "cred-1": "p" } };
  const added = withDeviceWrap(base, { id, label: "Chrome on Windows", pub: "PUB", added: 5 }, "WRAP");
  assert.deepEqual(base, { obj: { v: 1, servers: [] }, keys: { "cred-1": "p" } }, "input untouched");
  assert.equal(added.keys[DEVICE_PREFIX + id], "WRAP");
  assert.equal(added.obj.devices[id].label, "Chrome on Windows");
  assert.equal(deviceEntryOf(added.keys, { id }), "WRAP");
  const removed = withoutDevice(added, id);
  assert.deepEqual(removed.keys, { "cred-1": "p" });
  assert.equal(removed.obj.devices, undefined, "an empty devices map disappears");
});

await test("mergeDeviceMeta: union of labels, pruned to the merged keys", () => {
  const a = newDeviceId(), b = newDeviceId(), c = newDeviceId();
  const theirs = { devices: { [a]: { label: "A" }, [c]: { label: "C" } } };
  const ours = { devices: { [b]: { label: "B" } } };
  const keys = { [DEVICE_PREFIX + a]: "1", [DEVICE_PREFIX + b]: "2" }; // c was removed elsewhere
  assert.deepEqual(Object.keys(mergeDeviceMeta(theirs, ours, keys)).sort(), [a, b].sort());
  assert.equal(pruneDeviceMeta({ devices: { "bad id": {} } }, {}).devices, undefined);
});

await test("the blob cap leaves room for MAX_DEVICE_WRAPS device wraps and passkeys", async () => {
  // home/main.go maxBlobBytes (24 KiB) — mirrored here as the envelope budget.
  const MAX_BLOB = 24 << 10;
  const dek = await generateDEK();
  const keys = {};
  for (let i = 0; i < 8; i++) keys[bytesToB64url(crypto.getRandomValues(new Uint8Array(64)))] = bytesToB64url(crypto.getRandomValues(new Uint8Array(60)));
  for (let i = 0; i < MAX_DEVICE_WRAPS; i++) {
    const { pub } = await generateDeviceKeypair();
    keys[DEVICE_PREFIX + newDeviceId()] = await wrapDEKForDevice(dek, pub);
  }
  const sealed = await sealBlob({ v: 1, servers: [] }, dek, keys);
  assert.ok(sealed.length <= MAX_BLOB, "envelope " + sealed.length + " > " + MAX_BLOB);
});

if (failures) {
  console.log("\n" + failures + " FAILED");
  process.exit(1);
}
console.log("\nALL PASSED");
