import Foundation

// 🤖 The words of "make sure you can always get back in", in one place: the
// native twin of home/web/static/lockoutcopy.js. Change a string in BOTH
// files: home/test/lockoutcopy.test.mjs parses the table below and fails on
// any drift from the web's.
//
// Keep the table one `"id": "text",` per line between the markers: the test
// reads it with a line regex, not a Swift parser.
public enum LockoutCopy {
    public static let strings: [String: String] = [
        // BEGIN LOCKOUT_COPY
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
        "way.noprf.title": "One more thing",
        "way.noprf.sub": "Your password manager can sign you in, but it can’t lock your messages. Make a phrase to do that.",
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
        "beat.title": "Saving your way back in",
        "beat.key": "Key saved",
        "beat.phrase": "Phrase saved",
        "locked.title": "Unlock your spaces",
        "locked.line": "Your spaces are locked on this {device}. Unlock them once and it’ll remember.",
        "locked.phrase": "Use your phrase or another way",
        "locked.why.wrongKey": "Your saved key can’t open your spaces here. It should still work where you saved it.",
        "locked.why.noKey": "Your saved key signs you in, but it can’t open your spaces yet. Unlock them another way.",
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
        "invite.text": "I’ve lost access to Eleven. Could you send me a new invite?",
        "invite.copied": "Message copied. Send it to someone in your spaces.",
        "keyfix.button": "Fix this",
        "keyfix.button.label": "Fix this: {name}",
        "keyfix.title": "Let this key open your spaces",
        "keyfix.line": "It signs you in, but it can’t open your spaces yet. Use it once now and it’ll be able to.",
        "keyfix.go": "Use this key",
        "keyfix.done": "Done. This key can open your spaces now.",
        "keyfix.failed": "That didn’t save, so nothing has changed. Check your connection and try again.",
        "ways.added": "Added. This key can open your spaces.",
        "ways.addedNotYet": "The key is added, but it can’t open your spaces yet. Go back to your spaces and we’ll try again.",
        "fresh.title": "Start fresh?",
        "fresh.sub": "You’ll set up new keys and keep your account. Here’s what happens:",
        "fresh.1": "Your spaces won’t be deleted, and the ones on this {device} will be added to your new list. If you’re signed in to others in a browser, open them there and save them to your Eleven account. For the rest, you’ll need a new invite.",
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
        "fresh.elsewhere": "Your spaces got a new key on another device. Unlock them here once and this {device} will remember.",
        "push.title": "Get a notification when another device asks to open your spaces",
        "push.sub": "So approving works even when Eleven isn’t open here.",
        "push.on": "Turn on",
        "push.later": "Not now",
        "approver.title": "This {device} can’t approve your other devices yet",
        "approver.sub": "Sign in to your Eleven account here, and it can let a new phone or browser open your spaces.",
        "approver.go": "Sign in",
        "approver.later": "Not now",
        // END LOCKOUT_COPY
    ]

    /// The string for an id, with {name} placeholders filled. An unknown id
    /// is a bug: it traps in Debug and shows the id (never blank) in Release.
    public static func t(_ id: String, _ vars: [String: String] = [:]) -> String {
        guard var s = strings[id] else {
            assertionFailure("missing lockout copy: \(id)")
            return id
        }
        for (k, v) in vars { s = s.replacingOccurrences(of: "{\(k)}", with: v) }
        return s
    }
}
