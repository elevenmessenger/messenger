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
