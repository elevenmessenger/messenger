// 🤖 Tests for checking that somebody who joined is who was invited
// (invitebinds.js): one link, several, and a key that matches none.
//   node --test test/invitebinds.test.mjs
import { beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { bindMac, deriveInvite, generateUserKeypair, randomSecret } from "../web/static/crypto.js";
import { rememberInviteBindKey, verifyInviteBindings } from "../web/static/invitebinds.js";

const KEPT = "lchat_invite_binds";
let kept;
beforeEach(() => { kept = {}; });
globalThis.localStorage = { getItem: (k) => kept[k] ?? null, setItem: (k, v) => { kept[k] = String(v); } };
const stored = () => JSON.parse(kept[KEPT]);

const link = async () => (await deriveInvite(randomSecret())).bindKey;
const { publicKey } = await generateUserKeypair(), other = (await generateUserKeypair()).publicKey;
const joined = async (key, more) => ({ user_id: "isla", public_key: publicKey, bind_mac: await bindMac(key, publicKey), ...more });
// check: who raised the alert.
const check = async (roster) => {
  const alerts = [];
  const unverified = await verifyInviteBindings(roster, (uid, key, ok) => { if (!ok) alerts.push(uid); });
  return { alerts, unverified };
};

test("one link is kept as it always was", async () => {
  const key = await link();
  rememberInviteBindKey("isla", key);
  assert.deepEqual(stored(), { isla: key });
  assert.deepEqual(await check([await joined(key)]), { alerts: [], unverified: 0 });
});

test("sent again, either link will do", async () => {
  const [first, second, third] = [await link(), await link(), await link()];
  kept[KEPT] = JSON.stringify({ isla: first }); // from before this file
  rememberInviteBindKey("isla", second);
  assert.deepEqual(stored(), { isla: [first, second] });
  for (const key of [first, second]) assert.deepEqual((await check([await joined(key)])).alerts, []);
  assert.deepEqual((await check([await joined(third)])).alerts, ["isla"], "a link nobody here made");
  assert.deepEqual((await check([await joined(second, { public_key: other })])).alerts, ["isla"], "a key that was swapped");
  rememberInviteBindKey("isla", second);
  assert.deepEqual(stored(), { isla: [first, second] }, "no link twice");
});

test("a key that matches none raises it with one link too", async () => {
  rememberInviteBindKey("isla", await link());
  assert.deepEqual((await check([await joined(await link())])).alerts, ["isla"]);
  kept[KEPT] = JSON.stringify({ isla: [] });
  assert.deepEqual((await check([await joined(await link())])).alerts, ["isla"], "and with nothing readable kept");
});

test("ten links for a person, five hundred people", async () => {
  const keys = await Promise.all(Array.from({ length: 12 }, link));
  for (const k of keys) rememberInviteBindKey("isla", k);
  assert.deepEqual(stored().isla, keys.slice(2));
  const people = Array.from({ length: 501 }, (_, i) => "p" + i);
  for (const p of people) rememberInviteBindKey(p, "k");
  await check([{ user_id: "isla" }, ...people.map((user_id) => ({ user_id }))]);
  assert.equal(Object.keys(stored()).length, 500);
  assert.ok(stored().p500 && !stored().isla, "the oldest go first");
});

test("who's gone, who hasn't joined, and who has no MAC", async () => {
  for (const uid of ["gone", "waiting", "old"]) rememberInviteBindKey(uid, await link());
  assert.deepEqual(await check([{ user_id: "waiting", public_key: "" }, { user_id: "old", public_key: publicKey }]), { alerts: [], unverified: 1 });
  assert.deepEqual(Object.keys(stored()), ["waiting", "old"]);
  kept = {};
  assert.deepEqual(await check([]), { alerts: [], unverified: null });
});

test("a link made during a check isn't lost", async () => {
  const [first, second] = [await link(), await link()];
  rememberInviteBindKey("isla", first);
  const checking = check([await joined(first)]);
  const during = check([await joined(first)]);
  rememberInviteBindKey("isla", second);
  await Promise.all([checking, during]);
  assert.deepEqual(stored(), { isla: [first, second] });
});
