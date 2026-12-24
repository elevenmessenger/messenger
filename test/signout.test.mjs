// 🤖 Tests for what someone is asked before a browser signs out (signout.js):
// each promise only when it's known to be true.  node --test test/signout.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { signOutCase, SIGN_OUT_WORDS } from "../web/static/signout.js";

test("saved: only when this key's save was confirmed, whatever the space says", () => {
  for (const onlyHere of [true, false, undefined]) assert.equal(signOutCase({ saved: true, justSaved: true, onlyHere }), "saved");
});

test("again: saved before now, so it's what they did and not a promise about today", () => {
  for (const claimed of [true, false]) assert.equal(signOutCase({ saved: true, justSaved: false, claimed, onlyHere: true }), "again");
  assert.doesNotMatch(SIGN_OUT_WORDS.again.body, /is saved/);
  assert.equal(signOutCase({ saved: false, justSaved: true, onlyHere: false }), "elsewhere", "somebody else's save");
});

test("away: a space that has signed them out, whatever was saved before", () => {
  for (const saved of [true, false]) for (const justSaved of [true, false]) for (const onlyHere of [true, false])
    assert.equal(signOutCase({ away: true, saved, justSaved, onlyHere }), "away");
  assert.doesNotMatch(SIGN_OUT_WORDS.away.body, /account|save/i);
});

test("only: not saved, and the space says there's nowhere else", () => {
  assert.equal(signOutCase({ saved: false, claimed: false, onlyHere: true }), "only");
});

test("elsewhere: another device, and everything we can't tell", () => {
  for (const onlyHere of [false, undefined, null, "yes"]) assert.equal(signOutCase({ saved: false, onlyHere }), "elsewhere");
  assert.equal(signOutCase({ saved: false, claimed: true, onlyHere: true }), "elsewhere", "an old record says it was saved");
});

test("nobody is told their chats are lost unless they would be", () => {
  assert.match(SIGN_OUT_WORDS.only.body, /for good/);
  for (const which of ["saved", "again", "elsewhere"]) assert.doesNotMatch(SIGN_OUT_WORDS[which].body, /for good|lose/);
});
