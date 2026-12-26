// 🤖 lockoutcopy.js: every string of the "make sure you can always get back
// in" step (home/web/static/homewayin.js) and of the way out when you're
// locked out (homelockedout.js), in one place, because the iPhone and Mac
// apps say the same words. LChatCore's LockoutCopy.swift carries the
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

  // the locked screen: one message, one button, one quiet link, and the one
  // sheet behind it (lockedscreen.js, homelockedout.js; natively LockedScreen).
  // locked.phrase is that link when the account has a phrase. The other
  // approved wording for it is out.link's.
  "locked.title": "Unlock your spaces",
  "locked.line": "Your spaces are locked on this {device}. Unlock them once and it’ll remember.",
  "locked.phrase": "Use your phrase or another way",
  // instead of locked.line, once a saved key was used here and didn’t open them
  "locked.why.wrongKey": "Your saved key can’t open your spaces here. It should still work where you saved it.",
  "locked.why.noKey": "Your saved key signs you in, but it can’t open your spaces yet. Unlock them another way.",
  // the apps only: a key picked while already signed in on an iPhone, and a Mac
  // whose sign-in has moved to the browser
  "locked.iphone.wrongKey": "That key can’t open your spaces here. If you have one in Apple Passwords, try that one.",
  "mac.browser": "Carry on in your browser, or choose another way.",
  "ways.title": "Other ways in",
  "ways.sub.phrase": "Your spaces are locked with your phrase. We never keep a copy, so we can’t unlock them for you.",
  "ways.unlock": "Unlock your spaces",
  "ways.cant": "If you can’t unlock them",
  "ways.account": "Use a different account",

  "out.link": "I don’t have another device",
  "out.hint": "Nothing after a minute? Your other device may not be signed in to your Eleven account.",
  "out.sub": "Your spaces are locked with keys only your devices hold. We never keep a copy, so we can’t unlock them for you.",
  "out.key": "Use your saved key",
  "out.key.sub": "In iCloud Keychain or your password manager",
  "out.key.tried": "It didn’t open them here. Try it where you saved it.",
  "out.phrase": "Use your sign-in phrase",
  "out.phrase.sub": "The seven words in your password manager",
  "out.invite": "Ask someone to re-invite you",
  "out.invite.sub": "Anyone in your spaces can send a new invite",
  "out.fresh": "Start fresh",
  "out.fresh.sub": "Set up new keys, then rejoin your spaces",
  "out.lost": "I’ve lost my phrase",
  "out.stuck": "Still stuck?",
  "out.stuck.sub": "Send us your support code. It opens nothing.",
  "out.copy": "Copy code",
  "out.copied": "Support code copied",
  "out.back": "Back",
  "out.loadFailed": "Couldn’t open that. Check your connection and try again.",
  // the message someone sends to be invited back
  "invite.text": "I’ve lost access to Eleven. Could you send me a new invite?",
  "invite.copied": "Message copied. Send it to someone in your spaces.",
  // a saved key that signs in but can’t unlock: put right in one step
  "keyfix.button": "Fix this",
  "keyfix.button.label": "Fix this: {name}",
  "keyfix.title": "Let this key open your spaces",
  "keyfix.line": "It signs you in, but it can’t open your spaces yet. Use it once now and it’ll be able to.",
  "keyfix.go": "Use this key",
  "keyfix.done": "Done. This key can open your spaces now.",
  "keyfix.failed": "That didn’t save, so nothing has changed. Check your connection and try again.",
  "ways.added": "Added. This key can open your spaces.",
  "ways.addedNotYet": "The key is added, but it can’t open your spaces yet. Go back to your spaces and we’ll try again.",
  // Start fresh
  "fresh.title": "Start fresh?",
  "fresh.sub": "You’ll set up new keys and keep your account. Here’s what happens:",
  "fresh.1": "Your spaces won’t be deleted, but your new list will start empty. If you’re still signed in to a space in a browser, open it there and save it to your Eleven account. For the others, you’ll need a new invite.",
  "fresh.2": "The old locked list is kept for 30 days. If your other device turns up, you can still open it from there.",
  "fresh.3": "You make a phrase now, so this can’t happen again.",
  "fresh.key": "Your saved key may still open your spaces where you saved it. If you can get to that browser or app, try there first.",
  "fresh.lost": "Your old phrase will stop working. If you might still have it saved somewhere, look there first.",
  "fresh.note": "Older messages may not come back. That depends on how each space is set up.",
  "fresh.go": "Start fresh",
  "fresh.no": "Not now",
  "fresh.expired": "That took a little while. Go back and confirm it’s you again.",
  "fresh.taken": "That phrase can’t be used. Go back and swap a word.",
  "fresh.failed": "Couldn’t start fresh, so nothing has changed. Check your connection and try again.",
  "fresh.done": "You’re set up again",
  "fresh.done.sub": "Your phrase can open your spaces on any device.",
  "fresh.rejoin": "Rejoin your spaces",
  "fresh.rejoin.sub": "Still signed in to a space in a browser? Open it there and choose Save to your Eleven account from its menu. For the others, ask someone there for a new invite. Each one lands here.",
  "fresh.ask": "Ask for an invite",
  "fresh.back.one": "1 space from your old list is back.",
  "fresh.back.many": "{n} spaces from your old list are back.",
  // a device whose key no longer opens the list
  "fresh.elsewhere": "Your spaces got a new key on another device. Unlock them here once and this {device} will remember.",
  // web: offer approval notifications
  "push.title": "Get a notification when another device asks to open your spaces",
  "push.sub": "So approving works even when Eleven isn’t open here.",
  "push.on": "Turn on",
  "push.later": "Not now",
  // apps: spaces here, but not signed in to an account
  "approver.title": "This {device} can’t approve your other devices yet",
  "approver.sub": "Sign in to your Eleven account here, and it can let a new phone or browser open your spaces.",
  "approver.go": "Sign in",
  "approver.later": "Not now",
};

// lt fills {name} placeholders; an unknown id is a bug, so it throws rather
// than show a raw id to someone.
export function lt(id, vars = {}) {
  const s = LOCKOUT_COPY[id];
  if (s === undefined) throw new Error("missing lockout copy: " + id);
  return s.replace(/\{(\w+)\}/g, (m, k) => (k in vars ? String(vars[k]) : m));
}
