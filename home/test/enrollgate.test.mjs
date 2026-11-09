// 🤖 Tests for /enroll's WebAuthn gate (enrollgate.js): the live-session save
// must run before any "this browser can't sign you in" — in-app browsers
// lack WebAuthn but can still finish a save with the session they hold.
import test from "node:test";
import assert from "node:assert/strict";
import { afterReuse, bootShowsCard, NO_WEBAUTHN_LINE } from "../web/static/enrollgate.js";

test("afterReuse: a browser with WebAuthn falls back to the ceremony", () => {
  assert.equal(afterReuse({ webauthn: true, sealed: false }), "ceremony");
  // Sealed still tries the ceremony first — a sign-in there may open the list
  // (saveSecurely turns a dismissed one into the unlock-at-home pointer).
  assert.equal(afterReuse({ webauthn: true, sealed: true }), "ceremony");
});

test("afterReuse: without WebAuthn, never offers a ceremony it can't run", () => {
  assert.equal(afterReuse({ webauthn: false, sealed: true }), "unlock-at-home",
    "signed in with a list this browser can't open: point home, never a second account");
  assert.equal(afterReuse({ webauthn: false, sealed: false }), "no-webauthn");
});

test("bootShowsCard: only the join's hands-free save holds the card back — WebAuthn or not", () => {
  assert.equal(bootShowsCard({ hasPayload: true, auto: true }), false);
  assert.equal(bootShowsCard({ hasPayload: true, auto: false }), true);
  assert.equal(bootShowsCard({ hasPayload: false, auto: false }), true, "an invalid request shows its error card");
});

test("NO_WEBAUTHN_LINE: plain, no mechanism words", () => {
  assert.ok(!/passkey|backup/i.test(NO_WEBAUTHN_LINE));
  assert.ok(/isn’t saved yet/.test(NO_WEBAUTHN_LINE));
});

// 🤖 The join's hands-free save keeps a one-moment face over the card. Any
// path that ASKS the person something must lift it first, or the save hangs
// behind the face with no visible way on (the replace guard did).
import { readFileSync } from "node:fs";
test("enroll.js: every prompt shows the card before asking", () => {
  const src = readFileSync(new URL("../web/static/enroll.js", import.meta.url), "utf8");
  for (const fn of ["confirmReplace", "offerUnlockAtHome", "offerCreate"]) {
    const at = src.indexOf("function " + fn + "(");
    assert.ok(at >= 0, fn + " exists");
    const body = src.slice(at, src.indexOf("\n}\n", at));
    const ask = body.search(/actions\.textContent = ""|new Promise/);
    const show = body.indexOf("showBody()");
    assert.ok(show >= 0 && show < ask, fn + " calls showBody() before building its prompt");
  }
});
