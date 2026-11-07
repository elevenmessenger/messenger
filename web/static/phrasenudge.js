// 🤖 The welcome's phrase nudge, web half (decision 5c of the phrase mockups,
// docs/onboarding-flows/phrase § H): once, as Eleven's welcome ends, IF the
// member's spaces open on exactly one device (this browser) and they have no
// phrase yet — "Make a phrase" opens the Eleven home page in a new tab (a
// space's own origin can't hold the account's key), "Not now" quiets it for
// 30 days.
//
// A space can't see the account's keys, so the "only this browser" fact comes
// from home itself: the sign-in-first join's trip back carries sole=1
// (home.js consumeJoinReturn), trusted only behind this space's own nonce
// (prejoin.js), and join.js records it here. Pure + storage-injected, so Node
// tests it (test/phrasenudge.test.mjs).

export const SOLE_KEY = "lchat_home_sole_key";
export const SNOOZE_KEY = "lchat_phrase_nudge_until";
export const SNOOZE_MS = 30 * 24 * 60 * 60 * 1000;

// noteSoleKey records what the latest sign-in-first return said. Any return
// that doesn't say "sole" clears it — the newest word from home wins.
export function noteSoleKey(storage, sole) {
  try {
    if (sole) storage.setItem(SOLE_KEY, "1"); else storage.removeItem(SOLE_KEY);
  } catch { /* no storage — the nudge simply never shows */ }
}

// phraseNudgeDue: home said this browser is the account's only key, the
// space's access is saved to that account (or there's no key to speak of),
// and it isn't snoozed.
export function phraseNudgeDue({ storage, now, enrolled }) {
  try {
    if (!enrolled) return false;
    if (storage.getItem(SOLE_KEY) !== "1") return false;
    return !(Number(storage.getItem(SNOOZE_KEY) || "0") > now);
  } catch {
    return false;
  }
}

export function snoozePhraseNudge(storage, now) {
  try { storage.setItem(SNOOZE_KEY, String(now + SNOOZE_MS)); } catch { /* shows again next time */ }
}

// The offer is spent once taken: the phrase is made on home, which the space
// can't see, so it doesn't wait to hear back.
export function spendPhraseNudge(storage) {
  noteSoleKey(storage, false);
}

// makePhraseURL: the home page, told to open "Make your phrase" as soon as
// the spaces are open there (home.js § the #make-phrase deep link).
export function makePhraseURL(homeOrigin) {
  return String(homeOrigin || "").replace(/\/$/, "") + "/#make-phrase";
}
