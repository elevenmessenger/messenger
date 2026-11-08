// 🤖 The welcome's phrase nudge, web half (the phrase mockups § H, decision
// 5): a trailing beat after "you're all set" offering a phrase — "Make a
// phrase" opens the Eleven home page in a new tab (a space's own origin
// can't hold the account's key), "Not now" quiets it for 30 days.
//
// Deliberately, the space is told NOTHING about the account's keys (how many
// devices open it, whether it has a phrase): that posture stays between the
// member and home. The space only knows the member came back from home
// signed in with their key ready (the sign-in-first join's key=1, trusted
// behind the space's own nonce — prejoin.js), and HOME decides at
// "#make-phrase" time: the card when this browser is the only way in, a
// short "you're already covered" otherwise (home.js consumeMakePhraseLink).
// Pure + storage-injected, so Node tests it (test/phrasenudge.test.mjs).

export const HOME_KEY_RETURN = "lchat_home_key_return";
export const SNOOZE_KEY = "lchat_phrase_nudge_until";
export const SNOOZE_MS = 30 * 24 * 60 * 60 * 1000;

// noteHomeReturn records the latest sign-in-first return: came back signed
// in with the key ready, or not.
export function noteHomeReturn(storage, keyReady) {
  try {
    if (keyReady) storage.setItem(HOME_KEY_RETURN, "1"); else storage.removeItem(HOME_KEY_RETURN);
  } catch { /* no storage — the nudge simply never shows */ }
}

// phraseNudgeDue: signed in at home with the key ready, this space's access
// saved to that account, and not snoozed here.
export function phraseNudgeDue({ storage, now, enrolled }) {
  try {
    if (!enrolled) return false;
    if (storage.getItem(HOME_KEY_RETURN) !== "1") return false;
    return !(Number(storage.getItem(SNOOZE_KEY) || "0") > now);
  } catch {
    return false;
  }
}

export function snoozePhraseNudge(storage, now) {
  try { storage.setItem(SNOOZE_KEY, String(now + SNOOZE_MS)); } catch { /* the run-local guard still holds */ }
}

// The offer is spent once taken: the rest happens on home, which the space
// can't see, so it doesn't wait to hear back.
export function spendPhraseNudge(storage) {
  noteHomeReturn(storage, false);
}

// makePhraseURL: the home page, told to take it from there.
export function makePhraseURL(homeOrigin) {
  return String(homeOrigin || "").replace(/\/$/, "") + "/#make-phrase";
}
