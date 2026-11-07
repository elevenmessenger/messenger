// 🤖 Phrase sign-in — every string the phrase surfaces show, in one place.
// These are the words Paul signed off in the phrase mockups (docs/
// onboarding-flows/phrase, "Copy table", 2026-11-05/07): change one here
// only with the same sign-off. The natives carry the same strings (LChatCore
// PhraseCopy.swift), and home/test/phrasecopy.test.mjs pins the two
// together, so a reworded string can't drift between web and app.
//
// Voice rules this table already obeys (CLAUDE.md): sentence case, lock-and-
// key words, never "passkey" or "backup" in new copy (decision 12 leaves the
// shipped "Sign in with a passkey" rows for a separate pass).

export const PHRASE_COPY = {
  // sign-in door + entry (A, D)
  "door.phrase": "Use a secure phrase",
  "signin.title": "Sign in with your phrase",
  "signin.sub": "Type it or paste it. Spaces or dashes both work.",
  "signin.label": "Your phrase",
  "signin.placeholder": "word-word-word-word…",
  "signin.show": "Show",
  "signin.hide": "Hide",
  "signin.showLabel": "Show your phrase",
  "signin.hideLabel": "Hide your phrase",
  "signin.submit": "Unlock",
  "signin.busy": "Unlocking your spaces…",
  "signin.notMatched": "That phrase didn't match. Check each word and try again.",
  "signin.rateLimited": "Too many tries. Wait a minute, then try again.",
  "signin.remembered": "Unlocked. This {device} will open your spaces from now on.",
  // make (B)
  "card.title": "Make your phrase",
  "card.why": "Eleven doesn't use passwords — they're too easy to guess and too often reused. A few random words are far harder to crack, and easier to remember.",
  "card.intro": "Swap any word you don't like for a new one, or type your own words around them to make a sentence you'll remember.",
  "card.newWord": "New word",
  "card.newWordFor": "New word for word {n}",
  "card.wordLabel": "Word {n}",
  "card.addWord": "Add a word",
  "card.yours": "yours",
  "card.typedHint": "Your own words make it memorable. The random ones make it strong.",
  "card.meter.ok": "Strong enough",
  "card.meter.tooWeak": "Not strong enough yet. Add a word to make up for the ones you changed.",
  "card.meter.emptySlot": "Fill in every box.",
  "card.meter.shortWord": "Each word needs at least three letters.",
  "card.continue": "Use this phrase",
  "card.cancel": "Cancel",
  // save (C)
  "save.title": "Save your phrase",
  "save.body": "Eleven never sees your phrase and keeps no spare. If you lose it, and none of your devices can open your spaces, they stay locked for good.",
  "save.fieldLabel": "Your phrase",
  "save.copy": "Copy",
  "save.copied": "Copied",
  "save.pmHint": "Let your password manager save it, or write it down somewhere safe.",
  "save.confirm": "I've saved my phrase",
  "save.submit": "Save phrase",
  "save.back": "Back",
  "save.busy": "Saving your phrase…",
  "save.username": "Eleven account",
  "save.done": "Your phrase is saved.",
  "save.doneSub": "It can open your spaces on any device, even if you lose every one you use today.",
  "save.doneBtn": "Done",
  // a key that signs in but can't unlock (E)
  "noprf.title": "Add another way to unlock",
  "noprf.sub": "Save a key in your password manager. It's one more way to open your spaces, even if you lose this device.",
  "noprf.save": "Save a key in your password manager",
  "noprf.notice": "Your password manager can sign you in, but it can't unlock your spaces. Make a phrase to do that.",
  "noprf.kept": "The key is saved as a way to sign in.",
  "make": "Make a phrase",
  "notNow": "Not now",
  // sealed (F)
  "sealed.phrase": "Use a secure phrase",
  "sealed.otherKey": "Unlock with your password manager",
  "sealed.cancel": "Cancel",
  // manage (G)
  "manage.menu": "Ways to unlock",
  "manage.title": "Ways to unlock",
  "manage.sub": "Signing in proves it’s you. These hold the key that opens your saved spaces.",
  "manage.devices": "Devices",
  "manage.thisDevice": "This browser",
  "manage.pm": "In your password manager",
  "manage.pm.opens": "Opens your spaces",
  "manage.pm.signsOnly": "Signs you in, but can't unlock",
  "manage.phrase": "Phrase",
  "manage.phrase.none": "A phrase opens your spaces on any device, even if you lose every one listed here.",
  "manage.phrase.set": "Saved {date}. Opens your spaces on any device.",
  "manage.add": "Add a phrase",
  "manage.replace": "Replace your phrase",
  "manage.replace.body": "Your old phrase stops working as soon as you save the new one. Your spaces stay locked with the same key, so someone who has both your old phrase and an old copy of Eleven’s saved data could still open them. Replacing your phrase doesn’t protect against that.",
  "manage.addWay": "Add another way to unlock",
  // nudge (H)
  "nudge.chat1": "One last thing. Right now only this {device} holds the key to your spaces. If it’s ever lost, there’s no spare — not even I have one.",
  "nudge.chat2": "A phrase is a spare key that only you keep: a few words your password manager can save. Want to make one? It takes a minute.",
  "nudge.done": "Done. Your phrase can now open your spaces on any device. I never see it, so keep it somewhere safe.",
  "nudge.later": "No problem. You can make one any time from Ways to unlock.",
  "nudge.home": "Only this browser can open your saved spaces. Make a phrase, so losing it never locks you out.",
};

// t fills {name} placeholders; an unknown id is a bug, so it throws rather
// than render a raw key to someone.
export function t(id, vars = {}) {
  const s = PHRASE_COPY[id];
  if (s === undefined) throw new Error("missing phrase copy: " + id);
  return s.replace(/\{(\w+)\}/g, (m, k) => (k in vars ? String(vars[k]) : m));
}

// The meter's problem codes (phrasewords.js strength) → their sentence.
export const PROBLEM_COPY = {
  "too-weak": "card.meter.tooWeak",
  "empty-slot": "card.meter.emptySlot",
  "short-word": "card.meter.shortWord",
};
