// 🤖 Tests for how a browser knows its space has signed it out (turnedaway.js):
// only from the space's own word.  node --test test/turnedaway.test.mjs
import test from "node:test";
import assert from "node:assert/strict";

const store = new Map();
globalThis.localStorage = { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => store.set(k, v), removeItem: (k) => store.delete(k) };
const { nextStep, reading } = await import("../web/static/turnedaway.js");
const { listedToken, noteListed, storedSession, useListedToken } = await import("../web/static/owntoken.js");

test("reading: refused is the space's own 'not a member', and nothing else is", () => {
  assert.equal(reading(403, { error: "not a member" }), "refused");
  assert.equal(reading(200, { user_id: "u" }), "member");
  for (const [status, body] of [[403, { error: "blocked" }], [403, null], [401, { error: "not a member" }], [404, {}], [429, {}],
    [500, { error: "db error" }], [502, null], [503, { error: "not a member" }], [200, {}], [200, null]]) assert.equal(reading(status, body), "unknown", `${status}`);
});

test("nextStep: the line is only for when there's no better way in", () => {
  const stored = { token: "mine" };
  assert.equal(nextStep({ mine: "mine", stored, listed: "" }), "say");
  assert.equal(nextStep({ mine: "mine", stored, listed: "refused" }), "say");
  assert.equal(nextStep({ mine: "mine", stored, listed: "member" }), "adopt");
  assert.equal(nextStep({ mine: "mine", stored, listed: "unknown" }), "wait");
  assert.equal(nextStep({ mine: "mine", stored: null, listed: "" }), "reload", "signed out in another tab");
  assert.equal(nextStep({ mine: "mine", stored: { token: "newer" }, listed: "" }), "reload", "joined again in another tab");
});

test("nextStep: a page inside an app never loads itself again", () => {
  for (const stored of [null, { token: "mine" }, { token: "a browser's, from before" }]) for (const listed of ["", "member", "unknown"])
    assert.equal(nextStep({ mine: "mine", stored, listed, embedded: true }), "say");
});

test("the list's token is only a way back for the same key", () => {
  store.set("lchat_session", JSON.stringify({ token: "own", userPub: "P", userPriv: "K" }));
  assert.equal(listedToken("own"), "");
  noteListed({ token: "list", userPub: "P" }, { used: true });
  assert.equal(listedToken("own"), "list");
  assert.equal(listedToken("list"), "", "that's the one that was refused");
  useListedToken("another tab's");
  assert.equal(storedSession().token, "own");
  useListedToken("own");
  assert.deepEqual(storedSession(), { token: "list", userPub: "P", userPriv: "K" });
  noteListed({ token: "theirs", userPub: "someone else" }, { used: true });
  assert.equal(listedToken("own"), "");
});
