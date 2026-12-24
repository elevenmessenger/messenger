// 🤖 Tests for a browser's own token (owntoken.js): when a browser is sharing
// the saved list's token, what a save hands over, and that a swap that fails
// changes nothing.  node --test test/owntoken.test.mjs
import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";

const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k),
};
const { confirmSaved, justSaved, ownTokenDue, unconfirmSaved, noteListed, savedHere, tokenForList, takeOwnToken, sharesListToken, endOwnToken, forgetSession } = await import("../web/static/owntoken.js");

const me = { token: "list", name: "Sam", userPub: "P", userPriv: "K" };
const session = () => JSON.parse(store.get("lchat_session") || "null");
let asked, answer;
beforeEach(() => {
  store.clear();
  store.set("lchat_session", JSON.stringify(me));
  asked = [];
  answer = () => Response.json({ token: "own" });
  globalThis.fetch = async (url, o) => { asked.push([url, JSON.parse(o.body)]); return answer(); };
});

test("ownTokenDue: only a browser holding the list's token", () => {
  const listed = { token: "list", pub: "P" };
  assert.equal(ownTokenDue({ session: me, listed, enrolled: true }), true);
  assert.equal(ownTokenDue({ session: { ...me, token: "own" }, listed, enrolled: true }), false);
  assert.equal(ownTokenDue({ session: me, listed: null, enrolled: false }), false, "never saved: its token is already its own");
  assert.equal(ownTokenDue({ session: me, listed: null, enrolled: true }), true, "saved before there was a record");
  assert.equal(ownTokenDue({ session: me, listed: { token: "x", pub: "someone else" }, enrolled: false }), false);
  assert.equal(ownTokenDue({ session: null, listed, enrolled: true }), false);
});

test("a restored browser takes its own token, once", async () => {
  noteListed(me, { used: false });
  await takeOwnToken();
  assert.deepEqual(asked, [["/api/device/token", { token: "list", used: false }]]);
  assert.deepEqual(session(), { ...me, token: "own" }, "the rest of the session is untouched");
  await takeOwnToken();
  assert.equal(asked.length, 1);
  assert.equal(sharesListToken(), false);
});

test("the first save gives its token to the list, and later saves give the same one", async () => {
  assert.equal(tokenForList(me), "list");
  await takeOwnToken();
  assert.deepEqual(asked[0][1], { token: "list", used: true });
  assert.equal(tokenForList(session()), "list");
  assert.equal(session().token, "own");
  assert.equal(tokenForList({ token: "t2", userPub: "another person" }), "t2");
});

test("a swap that fails leaves the browser as it was, and is tried again", async () => {
  noteListed(me, { used: false });
  for (const bad of [() => { throw new TypeError("offline"); }, () => Response.json({ error: "too many devices" }, { status: 429 }),
    () => new Response("<html>", { status: 200 }), () => Response.json({})]) {
    answer = bad;
    await takeOwnToken();
    assert.deepEqual(session(), me);
    assert.equal(sharesListToken(), true);
  }
  answer = () => Response.json({ token: "own" });
  await takeOwnToken();
  assert.equal(session().token, "own");
  assert.equal(asked.at(-1)[1].used, true, "it has been connecting with the list's token since");
});

test("a session that changed meanwhile is left alone", async () => {
  noteListed(me, { used: false });
  answer = () => { store.set("lchat_session", JSON.stringify({ ...me, token: "newer" })); return Response.json({ token: "own" }); };
  await takeOwnToken();
  assert.equal(session().token, "newer");
  answer = () => { store.delete("lchat_session"); return Response.json({ token: "own" }); };
  store.set("lchat_session", JSON.stringify(me));
  await takeOwnToken();
  assert.equal(session(), null, "signed out while it was asking: stays signed out");
});

test("signing out says when the token is the list's, and leaves nothing behind", async () => {
  noteListed(me, { used: false });
  await endOwnToken(me);
  assert.deepEqual(asked.at(-1), ["/api/device/signout", { token: "list", saved: true }]);
  await endOwnToken({ ...me, token: "own" });
  assert.deepEqual(asked.at(-1)[1], { token: "own", saved: false });
  answer = () => { throw new TypeError("offline"); };
  await endOwnToken(me);
  store.set("lchat_home_enrolled", "1");
  store.set("lchat_home_enrol_pending", "nonce");
  forgetSession();
  assert.equal(store.size, 0, "what they saved isn't said of the next person");
});

test("savedHere: only once home confirms it, and only about this key", async () => {
  assert.equal(savedHere(), false);
  store.set("lchat_home_enrolled", "1");
  assert.equal(savedHere(), false, "an old record that doesn't say whose key it was");
  await takeOwnToken();
  assert.equal(savedHere(), false, "and moving off the list's token doesn't make it one");
  tokenForList(session());
  assert.equal(savedHere(), false, "a save that has only started");
  confirmSaved();
  assert.equal(savedHere(), true);
  tokenForList(session());
  assert.equal(savedHere(), true, "saving again and backing out doesn't undo the first");
  assert.equal(savedHere({ token: "t2", userPub: "another person" }), false);
  store.set("lchat_session", JSON.stringify({ ...me, token: "t2", userPub: "another person" }));
  tokenForList(session());
  assert.equal(savedHere(), false, "their own save has only started");
});

test("saving again: the last save stops counting until this one is confirmed", () => {
  tokenForList(me);
  confirmSaved();
  assert.deepEqual([savedHere(me), justSaved()], [true, true]);
  assert.equal(justSaved(Date.now() + 11 * 60 * 1000), false, "moments ago, not today");
  unconfirmSaved();
  assert.deepEqual([savedHere(me), justSaved()], [false, false]);
  assert.equal(tokenForList(me), "list", "the list is still handed the same token");
  confirmSaved();
  assert.deepEqual([savedHere(me), justSaved()], [true, true]);
});
