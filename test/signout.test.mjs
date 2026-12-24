// 🤖 Tests for what someone is asked before a browser signs out (signout.js):
// each promise only when it's known to be true.  node --test test/signout.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { signOutCase, SIGN_OUT_WORDS } from "../web/static/signout.js";

test("saved: only when this key's save was confirmed, whatever the space says", () => {
  for (const onlyHere of [true, false, undefined]) assert.equal(signOutCase({ saved: true, onlyHere }), "saved");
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
  for (const which of ["saved", "elsewhere"]) assert.doesNotMatch(SIGN_OUT_WORDS[which].body, /for good|lose/);
});
