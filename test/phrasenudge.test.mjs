// 🤖 The welcome's phrase nudge, web facts (web/static/phrasenudge.js).
//   node test/phrasenudge.test.mjs
import assert from "node:assert/strict";
import {
  SOLE_KEY, SNOOZE_KEY, SNOOZE_MS, noteSoleKey, phraseNudgeDue, snoozePhraseNudge, spendPhraseNudge, makePhraseURL,
} from "../web/static/phrasenudge.js";

function mem() {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k), m };
}
const now = 1_790_000_000_000;

{
  const s = mem();
  assert.equal(phraseNudgeDue({ storage: s, now, enrolled: true }), false, "home never said sole");
  noteSoleKey(s, true);
  assert.equal(s.getItem(SOLE_KEY), "1");
  assert.equal(phraseNudgeDue({ storage: s, now, enrolled: true }), true);
  assert.equal(phraseNudgeDue({ storage: s, now, enrolled: false }), false, "not saved to the account → no 'your spaces' key to speak of");
  snoozePhraseNudge(s, now);
  assert.equal(Number(s.getItem(SNOOZE_KEY)), now + SNOOZE_MS);
  assert.equal(SNOOZE_MS, 30 * 24 * 60 * 60 * 1000, "30 days (decision 5)");
  assert.equal(phraseNudgeDue({ storage: s, now: now + SNOOZE_MS - 1, enrolled: true }), false, "snoozed");
  assert.equal(phraseNudgeDue({ storage: s, now: now + SNOOZE_MS + 1, enrolled: true }), true, "the snooze ends");
  spendPhraseNudge(s);
  assert.equal(phraseNudgeDue({ storage: s, now: now + SNOOZE_MS + 1, enrolled: true }), false, "taken once");
  noteSoleKey(s, true);
  noteSoleKey(s, false);
  assert.equal(s.getItem(SOLE_KEY), null, "the newest word from home wins");
}
{
  const broken = { getItem() { throw new Error("denied"); }, setItem() { throw new Error("denied"); }, removeItem() { throw new Error("denied"); } };
  assert.equal(phraseNudgeDue({ storage: broken, now, enrolled: true }), false, "no storage → never shows");
  noteSoleKey(broken, true);
  snoozePhraseNudge(broken, now);
}
assert.equal(makePhraseURL("https://home.elevenmessenger.com"), "https://home.elevenmessenger.com/#make-phrase");
assert.equal(makePhraseURL("https://home.example/"), "https://home.example/#make-phrase");
console.log("phrasenudge: all tests passed");
