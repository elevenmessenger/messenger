// 🤖 lockoutcopy.js: every string of the "make sure you can always get back
// in" step (home/web/static/homewayin.js), in one place, because the iPhone
// and Mac apps say the same words. LChatCore's LockoutCopy.swift carries the
// same table and home/test/lockoutcopy.test.mjs fails if the two drift.
//
// {device} is "browser" here and "iPhone", "iPad" or "Mac" in the apps.
// No "passkey" in any of these: that word belongs to the system's own sheet.

export const LOCKOUT_COPY = {
  // the step
  "way.title": "Make sure you can always get back in",
  "way.sub": "Your messages are locked with a key on this {device}. Add a second key, so losing this {device} never locks you out.",
  "way.sub.devices": "Your messages are locked with keys on your devices. Add one that isn’t tied to a device, so losing them never locks you out.",
  "way.sub.phraseOnly": "Your messages are locked with a key on this {device}. Make a phrase, so losing this {device} never locks you out.",
  "way.joining": "Joining {space}",
  "way.join": "Join {space}",
  "way.icloud": "Keep it in iCloud Keychain",
  "way.icloud.sub": "Your iPhone, iPad and Mac can all open your spaces. Nothing to remember.",
  "way.manager": "Save it to your password manager",
  "way.manager.sub": "Any device signed in to it can open your spaces. Nothing to remember.",
  "way.phrase": "Use a phrase",
  "way.phrase.sub": "A few words you keep yourself. Works on any device.",
  "way.makePhrase": "Make a phrase",
  "way.skip": "Skip for now",
  "way.waiting": "Waiting for your device…",
  "way.saveFailed": "Couldn’t save your key. Check your connection and try again.",
  // the password manager can sign in but can't hold a key
  "way.noprf.title": "One more thing",
  "way.noprf.sub": "Your password manager can sign you in, but it can’t lock your messages. Make a phrase to do that.",
  // skipping: two warnings
  "skip.title": "Skip this for now?",
  "skip.warn": "Only this {device} will be able to open your spaces. If it’s cleared or lost, they can’t be opened again.",
  "skip.warn.devices": "Only your devices will be able to open your spaces. If they’re cleared or lost, your spaces can’t be opened again.",
  "skip.later": "You can add a second key any time from Ways to unlock. We’ll remind you.",
  "skip.add": "Add one now",
  "skip.anyway": "Skip anyway",
  "sure.title": "Are you sure?",
  "sure.warn": "If this {device} is cleared, lost or replaced, nobody can open your spaces again. Not us, not you. You’d have to be invited back and start over.",
  "sure.warn.devices": "If your devices are cleared, lost or replaced, nobody can open your spaces again. Not us, not you. You’d have to be invited back and start over.",
  "sure.tick": "I understand I could lose my spaces",
  "sure.go": "Skip and risk it",
  // saved
  "beat.title": "Saving your way back in",
  "beat.key": "Key saved",
  "beat.phrase": "Phrase saved",
};

// lt fills {name} placeholders; an unknown id is a bug, so it throws rather
// than show a raw id to someone.
export function lt(id, vars = {}) {
  const s = LOCKOUT_COPY[id];
  if (s === undefined) throw new Error("missing lockout copy: " + id);
  return s.replace(/\{(\w+)\}/g, (m, k) => (k in vars ? String(vars[k]) : m));
}
