// 🤖 adminspacewords.js: the words on Admin's Name and photo and Server pages,
// and what decides between them, kept free of the DOM so they can be tested
// (test/adminspacewords.test.mjs). Paul approved them on 25 December 2026, or
// they were in Eleven already; a change goes back through copy review.

// ---- name and photo ----
export const CONTACT = "Who to contact";
export const CONTACT_FOOT = "Shown to members, and to people you invite.";
export const DESCRIBE = "Describe it";
export const DESCRIBE_BOX = "What’s in the photo?";
export const SEE = "See the invitation";
export const SEE_SUB = "What people see when you invite them.";
export const SEAL = "Seal the space's name and photo";
export const SEAL_FOOT = "When it’s on, only people with an invite link or already in the space can read the name, photo and description. Messages are always locked, either way.";
export const SEAL_HOSTED = "While it’s off, the name can also be seen by the Eleven team.";
export const SEALED = "Sealed. Invite links you make from now on will open it.";
export const UNSEALED = "Not sealed any more. If you had a photo, add it again.";
export const INVALID = "That couldn’t be saved. A name can be up to 60 characters long, and the email address has to be a real one.";
export const SAVED = "Saved.";

// valid: what the server would say about it. While the space is sealed the
// server can't read any of this, so it's asked here too (internal/messenger's
// setGroup and isRoughEmail). Only what's in patch is looked at.
export function valid({ name, contact, email }) {
  const tooLong = (words) => [...words].length > 60; // as the server counts, not in halves of an emoji
  if (name !== undefined && (!name || tooLong(name))) return false;
  if (contact !== undefined && tooLong(contact)) return false;
  return !email || (email.length <= 120 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email));
}

// ---- server ----
export const HOSTED = "Updates are installed for you.";
export const WRONG = "When something’s wrong";
export const TEST = "Send test notification";
export const TEST_SUB = "Goes to everyone who has notifications on.";
export const tested = (n) => `Sent to ${n === 1 ? "1 device" : n.toLocaleString() + " devices"}.`;
export const AUTO = "Install updates automatically";
export const DOWNLOAD = "Download new versions automatically";
export const MAJOR = "Big version changes";
export const MAJOR_YES = "Install them too";
export const MAJOR_NO = "Wait for me";
export const held = (version) => `Version ${version} is ready, and is waiting for you.`;
export const pinned = (version) => `This space is being kept on version ${version}, so updates aren’t installed.`;
export const RESUME = "Start updates again";

// "2.0.0" is said "2.0". A build with no number has only its id.
export const spoken = (semver, id) => (semver ? semver.replace(/\.0$/, "") : id);
// majorOf: the big version a space is on now, for keeping it there.
export const majorOf = (semver) => (/^(\d+)\./.exec(semver || "") || [])[1] || "";
// newer: what the release feed has that this space doesn't, once it has been read.
export const newer = (u) => (u.checked_at && u.available_version && u.available_version !== u.build ? spoken(u.available_semver, u.available_version) : "");

// ---- names and photos that won't open ----
export const FIX = "Names and photos won’t open";
export const FIX_INTRO = "Names and photos are locked with a key that members pass to each other. If everyone who had it has gone, people who join can’t read them.";
export const FIX_LOST = "Profile photos, “about me” notes, apps and bots members made, and apps added for everyone will be lost for good. Names will come back as people open Eleven. Messages aren’t touched.";
export const FIX_GROUPS = "Open groups will become invite-only. You can open them again afterwards.";
export const FIX_GO = "Start with a new key…";
export const FIX_ASK = "Start with a new key? What’s listed above can’t be brought back.";
export const FIX_YES = "Start with a new key";
export const FIX_MADE = "Done. A new key has been made, and names will come back as people open Eleven.";
export const FIX_DONE = "Done. A new key will be made the next time someone opens this space."; // when it couldn't be made straight away
