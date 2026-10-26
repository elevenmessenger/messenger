// 🤖 Tests for removing a device so it sticks (devicekey.js § removal,
// backup-core.js's "removed" signal, sessionreuse.js forgetRemovedSession)
// against the shared vector the server and the natives read too
// (home/test/device-removal.vectors.json).
//   node home/test/deviceremoval.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  isTombstoned, capTombstones, withRemovedDevice, withoutTombstone, mergeTombstones,
  reconcileTombstones, deviceRevokeKey, deviceSessionTag, withDeviceWrap, MAX_TOMBSTONES,
} from "../web/static/devicekey.js";
import { importDEK } from "../web/static/crypto.js";
import {
  forgetRemovedSession, REMOVED_NOTE_KEY, PENDING_KEYS_KEY, checkRemoved, isRemovedResponse, onSessionRemoved,
} from "../web/static/sessionreuse.js";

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

const vec = JSON.parse(readFileSync(new URL("./device-removal.vectors.json", import.meta.url), "utf8"));
const A = vec.session.deviceId;
const B = "EBESExQVFhcYGRobHB0eHw";

await test("vector: revokeKey and tag derive from the DEK and device id", async () => {
  const dek = await importDEK(vec.session.dekRaw);
  const key = await deviceRevokeKey(dek, vec.session.deviceId);
  assert.equal(key, vec.session.revokeKey);
  assert.equal(await deviceSessionTag(key), vec.session.tag);
  // A different device under the same DEK gets a different key.
  assert.notEqual(await deviceRevokeKey(dek, B), key);
});

await test("vector: every tombstone case", () => {
  for (const c of vec.tombstoned) assert.equal(isTombstoned(c.obj, c.id), c.tombstoned, c.note);
  assert.equal(vec.maxTombstones, MAX_TOMBSTONES);
});

await test("vector: the removal edit and the explicit re-add", () => {
  const r = vec.remove;
  assert.deepEqual(withRemovedDevice(r.before, r.id, r.now), r.after);
  assert.equal(isTombstoned(r.after.obj, r.id), true);
  const a = vec.readd;
  const back = withDeviceWrap({ obj: withoutTombstone(r.after.obj, a.id), keys: r.after.keys },
    { id: a.id, label: "Chrome on Windows", pub: "BPUB2", added: a.added }, a.wrap);
  assert.deepEqual(back, a.after);
  assert.equal(isTombstoned(back.obj, a.id), false);
  assert.equal("removedDevices" in back.obj, false, "an empty tombstone map goes away");
});

await test("removal never mutates its input", () => {
  const before = JSON.parse(JSON.stringify(vec.remove.before));
  withRemovedDevice(before, B, 1);
  assert.deepEqual(before, vec.remove.before);
});

await test("tombstones are capped, newest kept, junk dropped", () => {
  const map = { junk: 5, [A]: "x" };
  for (let i = 0; i < MAX_TOMBSTONES + 5; i++) {
    const id = Buffer.alloc(16, i).toString("base64url");
    map[id] = 1000 + i;
  }
  const out = capTombstones(map);
  assert.equal(Object.keys(out).length, MAX_TOMBSTONES);
  assert.equal(Math.min(...Object.values(out)), 1000 + 5);
  assert.equal("junk" in out, false);
  assert.equal(A in out, false);
});

await test("a merge keeps removals made on either side", () => {
  const theirs = { removedDevices: { [A]: 100 } };
  const ours = { removedDevices: { [B]: 200, [A]: 50 } };
  assert.deepEqual(mergeTombstones(theirs, ours), { [A]: 100, [B]: 200 });
  assert.deepEqual(mergeTombstones({}, {}), {});
});

await test("reconcile: a removed device's wrap can't ride back in through a merge", () => {
  // Another writer's copy (taken before the removal) still has B's wrap.
  const merged = {
    obj: { v: 1, devices: { [B]: { label: "Old", added: 10 } }, removedDevices: { [B]: 100 } },
    keys: { "cred-x": "W1", ["device/" + B]: "WB" },
  };
  const out = reconcileTombstones(merged);
  assert.deepEqual(out.keys, { "cred-x": "W1" });
  assert.equal(out.obj.devices, undefined);
  assert.deepEqual(out.obj.removedDevices, { [B]: 100 });
});

await test("reconcile: a re-add newer than the tombstone wins, and the tombstone is spent", () => {
  const merged = {
    obj: { v: 1, devices: { [B]: { label: "Back", added: 300 } }, removedDevices: { [B]: 100 } },
    keys: { ["device/" + B]: "WB2" },
  };
  const out = reconcileTombstones(merged);
  assert.deepEqual(out.keys, { ["device/" + B]: "WB2" });
  assert.equal(out.obj.removedDevices, undefined);
});

await test("the removed signal: only a 401 carrying X-Eleven-Session: removed", () => {
  const res = (status, h) => ({ status, headers: { get: (k) => (k === "X-Eleven-Session" ? h : null) } });
  assert.equal(isRemovedResponse(res(401, "removed")), true);
  assert.equal(isRemovedResponse(res(401, null)), false);
  assert.equal(isRemovedResponse(res(200, "removed")), false);
  let heard = 0;
  onSessionRemoved(() => { heard++; });
  assert.doesNotThrow(() => checkRemoved(res(401, null)));
  assert.throws(() => checkRemoved(res(401, "removed")), (e) => e.removed === true);
  assert.equal(heard, 1);
  onSessionRemoved(null);
});

await test("forgetRemovedSession clears every home session key and leaves the note", () => {
  const store = () => {
    const m = new Map();
    return { m, getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) };
  };
  const ss = store();
  const ls = store();
  for (const k of ["home_token", "home_dek", "home_cred", "home_bound", PENDING_KEYS_KEY, "other"]) ss.setItem(k, "x");
  for (const k of ["home_session", "home_session_expires", "home_last_signin"]) ls.setItem(k, "x");
  forgetRemovedSession(ss, ls);
  assert.deepEqual([...ss.m.keys()], ["other"]);
  // The last-used door survives (a returning person is still returning).
  assert.deepEqual([...ls.m.keys()].sort(), ["home_last_signin", REMOVED_NOTE_KEY].sort());
});

if (failures) {
  console.log(`\n${failures} failure(s)`);
  process.exit(1);
}
console.log("\nall device-removal tests passed");
