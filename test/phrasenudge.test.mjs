// 🤖 The welcome's phrase nudge, web facts (web/static/phrasenudge.js).
//   node test/phrasenudge.test.mjs
import assert from "node:assert/strict";
import {
  HOME_KEY_RETURN, SNOOZE_KEY, SNOOZE_MS, noteHomeReturn, phraseNudgeDue, snoozePhraseNudge, spendPhraseNudge, makePhraseURL,
} from "../web/static/phrasenudge.js";

function mem() {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) };
}
const now = 1_790_000_000_000;

{
  const s = mem();
  assert.equal(phraseNudgeDue({ storage: s, now, enrolled: true }), false, "never came back from home signed in");
  noteHomeReturn(s, true);
  assert.equal(s.getItem(HOME_KEY_RETURN), "1");
  assert.equal(phraseNudgeDue({ storage: s, now, enrolled: true }), true);
  assert.equal(phraseNudgeDue({ storage: s, now, enrolled: false }), false, "access not saved to the account → nothing to speak of");
  snoozePhraseNudge(s, now);
  assert.equal(Number(s.getItem(SNOOZE_KEY)), now + SNOOZE_MS);
  assert.equal(SNOOZE_MS, 30 * 24 * 60 * 60 * 1000, "30 days (decision 5)");
  assert.equal(phraseNudgeDue({ storage: s, now: now + SNOOZE_MS - 1, enrolled: true }), false, "snoozed");
  assert.equal(phraseNudgeDue({ storage: s, now: now + SNOOZE_MS + 1, enrolled: true }), true, "the snooze ends");
  spendPhraseNudge(s);
  assert.equal(phraseNudgeDue({ storage: s, now: now + SNOOZE_MS + 1, enrolled: true }), false, "taken once");
  noteHomeReturn(s, true);
  noteHomeReturn(s, false);
  assert.equal(s.getItem(HOME_KEY_RETURN), null, "the newest return wins");
}
{
  const broken = { getItem() { throw new Error("denied"); }, setItem() { throw new Error("denied"); }, removeItem() { throw new Error("denied"); } };
  assert.equal(phraseNudgeDue({ storage: broken, now, enrolled: true }), false, "no storage → never shows");
  noteHomeReturn(broken, true);
  snoozePhraseNudge(broken, now);
}
assert.equal(makePhraseURL("https://home.elevenmessenger.com"), "https://home.elevenmessenger.com/#make-phrase");
assert.equal(makePhraseURL("https://home.example/"), "https://home.example/#make-phrase");
console.log("phrasenudge: all tests passed");
