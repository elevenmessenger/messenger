// 🤖 The locked screen's rules (lockedscreen.js): one message, one button, one
// quiet link, whatever the account has. LockedScreenTests.swift checks the apps.
//   node --test home/test/lockedscreen.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { LINK_WORDS, lockedScreen, MAIN_WORDS, otherWays } from "../web/static/lockedscreen.js";
import { requesterCopy } from "../web/static/approvals.js";
import { LOCKOUT_COPY } from "../web/static/lockoutcopy.js";

const screen = (ways, more = {}) => {
  const nd = more.nd || { phase: "idle" };
  return lockedScreen({ ways, words: requesterCopy(nd, more), ...more, nd });
};
const all = { phrase: true, passkey: true, device: true };
const both = { phrase: true, device: true, lost: true };

test("the button is the best way in and the link answers it", () => {
  for (const [ways, main, link] of [
    [all, "passkey", "otherWays"],
    [both, "device", "phraseOrOther"],
    [{ device: true, fresh: true }, "device", "noDevice"],
    [{ phrase: true, lost: true }, "phrase", "lostPhrase"],
    [{ fresh: true }, "device", "noDevice"],
    [{}, "device", "otherWays"], // the read didn't answer: never hide a way in
  ]) {
    const s = screen(ways);
    assert.deepEqual([s.main, s.link], [main, link], JSON.stringify(ways));
    assert.equal(s.title, "Unlock your spaces");
    assert.equal(s.line, "Your spaces are locked in this browser. Unlock them once and it’ll remember.");
  }
  assert.equal(LINK_WORDS.phraseOrOther, "Use your phrase or another way");
});

test("a passkey that was tried and didn't open the list stops leading, and stays in the sheet", () => {
  for (const [ways, main, link] of [
    [all, "device", "phraseOrOther"],
    [{ passkey: true, device: true }, "device", "otherWays"],
    [{ passkey: true, phrase: true }, "phrase", "otherWays"],
    [{ passkey: true }, "device", "otherWays"], // a device where it does work can approve this one
  ]) {
    const s = screen(ways, { tried: "wrongKey" });
    assert.deepEqual([s.main, s.link], [main, link], JSON.stringify(ways));
    assert.equal(s.line, LOCKOUT_COPY["locked.why.wrongKey"]);
    assert.equal(otherWays(ways, s.main).passkey, true);
    assert.equal(otherWays(ways, s.main).note, "");
  }
  assert.equal(screen(both, { tried: "wrongKey" }).main, "device", "nothing to do with accounts that have none");
});

test("a passkey with no key to the list: the line says so, and one that has a key still leads", () => {
  const s = screen(both, { tried: "noKey" });
  assert.deepEqual([s.main, s.line], ["device", LOCKOUT_COPY["locked.why.noKey"]]);
  assert.equal(screen(all, { tried: "noKey" }).main, "passkey");
  assert.equal(screen(both, { tried: "noKey", nd: { phase: "declined" } }).line, requesterCopy({ phase: "declined" }).line, "what just happened comes first");
});

test("offline offers only Try again", () => {
  const s = screen(null, { failed: true });
  assert.deepEqual([s.main, s.link], ["retry", ""]);
});

test("it never says locked before it knows", () => {
  const s = screen(null);
  assert.deepEqual([s.line, s.main, s.link, s.waiting], ["Checking your spaces…", "", "", true]);
});

test("waiting has nothing to press but the link", () => {
  const nd = { phase: "waiting" };
  const s = screen(both, { nd });
  assert.deepEqual([s.title, s.main, s.link, s.waiting], ["Open Eleven on your other device", "", "phraseOrOther", true]);
  assert.equal(screen(both, { nd, hinted: true }).line, LOCKOUT_COPY["out.hint"], "the hint takes the line's place");
  assert.equal(screen(null, { nd }).link, "otherWays", "asked straight from a join, before the read lands");
});

test("the codes", () => {
  let s = screen({ device: true }, { nd: { phase: "comparing", code: "482915" } });
  assert.deepEqual([s.title, s.code, s.main, s.link], ["Same code on both?", "482915", "codesMatch", "codesDontMatch"]);
  s = screen({ device: true }, { nd: { phase: "comparing", code: "482915", confirmed: true } });
  assert.deepEqual([s.code, s.main], ["482915", ""], "the other device's person may still be comparing");
  s = screen({ device: true }, { nd: { phase: "claiming" } });
  assert.deepEqual([s.line, s.main, s.link], ["Unlocking your spaces…", "", ""]);
});

test("a request that ended says why and asks again", () => {
  const key = { passkey: true, device: true };
  for (const phase of ["declined", "expired", "failed"]) {
    const s = screen(key, { nd: { phase } });
    assert.deepEqual([s.main, s.link], ["askAgain", "otherWays"]);
    assert.ok(s.line);
  }
  assert.equal(screen(all, { nd: { phase: "cancelled" }, stopped: true }).line, "Stopped. Nothing was shared.");
  assert.equal(screen(all, { nd: { phase: "cancelled" } }).main, "passkey", "taken back: as it was");
});

test("the sheet lists what the account has except the button", () => {
  const list = (ways, main) => { const o = otherWays(ways, main); return [o.phrase, o.passkey, o.device, o.fresh]; };
  assert.deepEqual(list(all, "passkey"), [true, false, true, false]);
  assert.deepEqual(list(all, "askAgain"), [true, true, false, false]);
  assert.deepEqual(list(both, "device"), [true, false, false, true]);
  assert.deepEqual(list({}, "device"), [true, true, false, false], "unread: offer both, never Start fresh");
});

test("with nothing left it says why, truthfully", () => {
  assert.equal(otherWays({ device: true, fresh: true }, "device").note, LOCKOUT_COPY["out.sub"]);
  assert.equal(otherWays({ phrase: true, lost: true }, "phrase").note, LOCKOUT_COPY["ways.sub.phrase"]);
  assert.equal(otherWays({ passkey: true }, "passkey").note, "");
  assert.equal(otherWays(both, "device").note, "");
});

test("every word is plain", () => {
  const { passkey: _, ...mains } = MAIN_WORDS; // the system's own word, already live
  for (const w of [...Object.values(mains), ...Object.values(LINK_WORDS)]) {
    assert.ok(w && !w.includes("—") && !/passkey/i.test(w), w);
  }
});
