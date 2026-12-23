// 🤖 The old list coming back after a fresh start (heldlist.js), over a pretend
// home that keeps versions like the real one.
//   node --test home/test/heldlist.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { bytesToB64url as b64url, generateDEK, kekFromPRF, openBlob, sealBlob, unpackBlob, unwrapDEK, wrapDEK } from "../web/static/crypto.js";
import { freshList, heldSpaces } from "../web/static/lockedout.js";
import { bringBackHeld } from "../web/static/heldlist.js";

const kek = (n) => kekFromPRF(new Uint8Array(32).fill(n));
const sp = (name, token = "old") => ({ url: `https://${name}.test`, name, credentials: { token } });
const names = (obj) => obj.servers.map((s) => s.name + ":" + s.credentials.token);
const withKey = (id, k) => (keys) => (keys[id] ? unwrapDEK(keys[id], k) : null);

// home: a new list, and the old ones it holds. `race` runs before each save.
async function home({ now = freshList(1), old = [{ v: 1, servers: [sp("a"), sp("b")] }], race = async () => {} } = {}) {
  const dek = await generateDEK();
  const h = { dek, version: 1, saves: 0, keys: { "phrase/v1": "p", "device/x": "d" } };
  h.bytes = await sealBlob(now, dek, h.keys);
  h.save = async (obj, keys = h.keys) => { h.bytes = await sealBlob(obj, dek, keys); h.version++; };
  h.list = async () => openBlob(h.bytes, dek);
  h.held = await Promise.all(old.map(async (obj) => {
    const d = await generateDEK();
    return { blob: b64url(await sealBlob(obj, d, { credMINE: await wrapDEK(d, await kek(1)) })) };
  }));
  h.run = (unlock, more = {}) => bringBackHeld({
    held: h.held, unlock, dek,
    fetchBlob: async () => ({ bytes: h.bytes, version: String(h.version) }),
    putBlob: async (bytes, version) => {
      await race(h);
      if (version !== String(h.version)) return null;
      h.bytes = bytes; h.saves++;
      return String(++h.version);
    }, ...more,
  });
  return h;
}

test("a saved key that opens the old list brings its spaces back", async () => {
  const h = await home();
  assert.equal((await h.run(withKey("credMINE", await kek(1)))).added, 2);
  const now = await h.list();
  assert.deepEqual(names(now.obj), ["a:old", "b:old"]);
  assert.deepEqual(now.obj.fresh, { at: 1 }, "the rest of the new list is as it was");
  assert.deepEqual(now.keys, h.keys, "and so is every way into it");
});

test("nothing comes back with another key, or another account's", async () => {
  for (const unlock of [withKey("credMINE", await kek(2)), withKey("credTHEIRS", await kek(1)), () => null]) {
    const h = await home(), was = h.bytes;
    assert.equal((await h.run(unlock)).added, 0);
    assert.equal(h.saves, 0);
    assert.equal(h.bytes, was);
  }
});

test("what's on the new list wins, and a space removed since stays removed", async () => {
  const h = await home({ now: { ...freshList(1), servers: [sp("a", "new")], removed: [{ url: "https://b.test", ts: 5 }] },
    old: [{ v: 1, servers: [sp("a"), sp("b"), sp("c")] }] });
  assert.equal((await h.run(withKey("credMINE", await kek(1)))).added, 1);
  const { obj } = await h.list();
  assert.deepEqual(names(obj), ["a:new", "c:old"]);
  assert.deepEqual(obj.removed, [{ url: "https://b.test", ts: 5 }]);
});

test("a save from somewhere else meanwhile is kept, keys and all", async () => {
  let once = 0;
  const h = await home({ race: async (h) => {
    if (once++) return;
    await h.save({ ...freshList(1), servers: [sp("joined", "new"), sp("a", "new")] }, { ...h.keys, credNEW: "w" });
  } });
  assert.equal((await h.run(withKey("credMINE", await kek(1)))).added, 1);
  const now = await h.list();
  assert.deepEqual(names(now.obj), ["joined:new", "a:new", "b:old"]);
  assert.equal(now.keys.credNEW, "w");
});

test("a list that never stops changing is left alone", async () => {
  const h = await home({ race: async (h) => h.save({ ...freshList(1), servers: [sp("mine", "new")] }) });
  await assert.rejects(h.run(withKey("credMINE", await kek(1))));
  assert.equal(h.saves, 0);
  assert.deepEqual(names((await h.list()).obj), ["mine:new"]);
});

test("a new list this tab can't open any more is never written", async () => {
  const h = await home();
  await assert.rejects(h.run(withKey("credMINE", await kek(1)), { dek: await generateDEK() }));
  assert.equal(h.saves, 0);
});

test("signed out while it ran: nothing is saved", async () => {
  const h = await home();
  assert.equal((await h.run(withKey("credMINE", await kek(1)), { wanted: () => false })).added, 0);
  assert.equal(h.saves, 0);
});

test("again, or with nothing kept any more, it changes nothing", async () => {
  const h = await home(), mine = withKey("credMINE", await kek(1));
  await h.run(mine);
  assert.equal((await h.run(mine)).added, 0);
  assert.equal(h.saves, 1);
  h.held = [];
  assert.equal((await h.run(mine)).added, 0);
});

test("one old list that won't open doesn't stop another", async () => {
  const h = await home();
  h.held.unshift({ blob: "AAAA" });
  assert.equal((await h.run(withKey("credMINE", await kek(1)))).added, 2);
});

test("started fresh twice: the newer old list has the last word", () => {
  const { servers } = heldSpaces([
    { servers: [sp("a", "newer")], removed: [{ url: "https://b.test", ts: 1 }] },
    { servers: [sp("a"), sp("b"), sp("c"), {}] }, {},
  ]);
  assert.deepEqual(names({ servers }), ["a:newer", "c:old"]);
});
