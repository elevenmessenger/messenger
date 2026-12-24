// 🤖 Being locked out: what's offered, and what comes back (lockedout.js).
//   node --test home/test/lockedout.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { freshList, HELD_MS, heldDue, heldKept, mergeHeld, rejoinDue, waysBack } from "../web/static/lockedout.js";

const DEV = "device/" + "A".repeat(22);
const apple = { kind: "siwa", id: "a" };
const phraseRow = { kind: "phrase", id: "phrase" };
const passkey = { kind: "passkey", id: "credAAAA" };

test("Start fresh only when nothing left can open the list", () => {
  assert.deepEqual(waysBack({ keys: { [DEV]: "w" }, anchors: [apple] }), { phrase: false, passkey: false, device: true, fresh: true, lost: false, tried: false });
  assert.deepEqual(waysBack({ keys: { [DEV]: "w", "phrase/v1": "w" }, anchors: [apple, phraseRow] }),
    { phrase: true, passkey: false, device: true, fresh: false, lost: true, tried: false });
  assert.deepEqual(waysBack({ keys: { [DEV]: "w", credAAAA: "w" }, anchors: [apple, passkey] }),
    { phrase: false, passkey: true, device: true, fresh: false, lost: false, tried: false });
});

test("a passkey this browser can't use still opens the list somewhere", () => {
  assert.deepEqual(waysBack({ keys: { credAAAA: "w" }, anchors: [passkey], webauthn: false }),
    { phrase: false, passkey: false, device: false, fresh: false, lost: false, tried: false });
});

test("a key that only signs in, a removed one, and half a phrase open nothing", () => {
  assert.equal(waysBack({ keys: { [DEV]: "w" }, anchors: [apple, passkey] }).fresh, true); // no wrap for it
  assert.equal(waysBack({ keys: { [DEV]: "w", credAAAA: "w" }, anchors: [apple] }).fresh, true); // removed
  assert.equal(waysBack({ keys: { [DEV]: "w" }, anchors: [phraseRow] }).fresh, true); // no wrap
  assert.equal(waysBack({ keys: { [DEV]: "w", "phrase/v1": "w" }, anchors: [apple] }).fresh, true); // not signed in
});

test("tried means every key that opens the list was tried here", () => {
  const keys = { credAAAA: "w", credBBBB: "w", credGONE: "w" }, anchors = [passkey, { kind: "passkey", id: "credBBBB" }];
  const tried = (ids, more = {}) => waysBack({ keys, anchors, tried: ids, ...more }).tried;
  assert.equal(tried([]), false);
  assert.equal(tried(["credAAAA"]), false, "the other one might");
  assert.equal(tried(["credAAAA", "credBBBB"]), true, "one taken off the account doesn't count");
  assert.equal(tried(["credAAAA"], { keys: {} }), false, "nothing to have tried");
});

test("Start fresh is offered once every key was tried here, and not before", () => {
  const keys = { [DEV]: "w", credAAAA: "w", credBBBB: "w" }, anchors = [passkey, { kind: "passkey", id: "credBBBB" }];
  assert.equal(waysBack({ keys, anchors, tried: ["credAAAA"] }).fresh, false);
  const all = waysBack({ keys, anchors, tried: ["credAAAA", "credBBBB"] });
  assert.deepEqual([all.fresh, all.lost, all.passkey], [true, false, true], "the key stays in the list too");
  const phrase = waysBack({ keys: { ...keys, "phrase/v1": "w" }, anchors: [...anchors, phraseRow], tried: ["credAAAA", "credBBBB"] });
  assert.deepEqual([phrase.fresh, phrase.lost], [false, true], "a phrase still opens it, unless it's lost");
  assert.equal(waysBack({ keys: { ...keys, "recovery/v9": "w" }, anchors, tried: ["credAAAA", "credBBBB"] }).fresh, false);
});

test("an unknown newer kind of key counts as a way in", () => {
  assert.equal(waysBack({ keys: { [DEV]: "w", "recovery/v9": "w" }, anchors: [apple] }).fresh, false);
});

test("a lost phrase can start fresh only when nothing else opens the list", () => {
  const both = { [DEV]: "w", "phrase/v1": "w" };
  assert.equal(waysBack({ keys: { ...both, credAAAA: "w" }, anchors: [phraseRow, passkey] }).lost, false);
  assert.equal(waysBack({ keys: { ...both, "recovery/v9": "w" }, anchors: [phraseRow] }).lost, false);
});

test("never offered on a failed read", () => {
  for (const x of [{ keys: null, anchors: [apple] }, { keys: { [DEV]: "w" }, anchors: null }]) {
    assert.deepEqual(waysBack(x), { phrase: false, passkey: false, device: false, fresh: false, lost: false, tried: false });
  }
});

test("the rejoin card shows until a space is back", () => {
  const obj = freshList(1000);
  assert.equal(rejoinDue(obj), true);
  assert.equal(rejoinDue({ ...obj, servers: [{ url: "https://a.test" }] }), false);
  assert.equal(rejoinDue({ v: 1, servers: [] }), false);
});

test("the old list is looked for once per browser, while it's kept", () => {
  const obj = freshList(1000);
  assert.equal(heldDue(obj, "", 2000), "1000");
  assert.equal(heldDue(obj, "1000", 2000), "");
  assert.equal(heldDue(obj, "500", 2000), "1000"); // an earlier fresh start
  assert.equal(heldDue(obj, "", 1000 + HELD_MS), "");
  assert.equal(heldDue({ servers: [] }, "", 2000), "");
});

test("a key looks for the old list for 30 days after a fresh start, however often", () => {
  assert.equal(heldKept(freshList(1000), 1000 + HELD_MS - 1), true);
  assert.equal(heldKept(freshList(1000), 1000 + HELD_MS), false);
  assert.equal(heldKept({ servers: [] }, 2000), false);
});

test("the old spaces come back beside what's there now", () => {
  const now = { ...freshList(1), servers: [{ url: "https://a.test", token: "new" }], removed: [{ url: "https://c.test", at: 5 }] };
  const held = { servers: [{ url: "https://a.test", token: "old" }, { url: "https://b.test", token: "b" }, { url: "https://c.test" }, {}] };
  const { obj, added } = mergeHeld(now, held);
  assert.equal(added, 1);
  assert.deepEqual(obj.servers, [{ url: "https://a.test", token: "new" }, { url: "https://b.test", token: "b" }]);
  assert.equal(now.servers.length, 1);
  assert.deepEqual(mergeHeld(now, null), { obj: now, added: 0, back: [] });
});
