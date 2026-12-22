// 🤖 wayin.js: when the sign-up step "Make sure you can always get back in"
// is due, as pure decisions (Node-tested: home/test/wayin.test.mjs). The
// screens are homewayin.js, loaded only when this says so.
//
// Why the step exists: a sign-in with Apple, Google or email makes the
// account's first key silently and keeps it in that one browser. Safari
// clears a site's storage after a week away, and then nothing opens the
// saved list ever again (David, 2026-12). So a save that leaves only device
// keys owes the person a second key: a phrase, or a key their password
// manager carries to every device.
//
// Why it comes AFTER the save and not before the join: home refuses a phrase
// on an account's first write (phrase.go phraseBlob), and an empty list must
// never be written, because having one is what lets an account create spaces.
// /enroll is where every join and every new space writes the list, so it
// parks the trip back here and sends the tab to the home page, which already
// holds everything needed to add a key. Whether the step shows is decided
// from the saved keys themselves, never from "we showed it once".
import { hasWayInBeyondDevices } from "./devicekey.js";

// The trip back to the space, this tab only: { url, name, at }.
export const TRIP_KEY = "home_way_in_trip";
// Set (any tab) from the save until the person adds a key or skips past both
// warnings, so closing the tab half-way brings the step back next time.
export const OWED_KEY = "home_way_in_owed";
// Past this the space has long since given up on the trip; the step still
// shows, it just ends on the list.
export const TRIP_TTL_MS = 60 * 60 * 1000;

export function tripRecord(url, name, now) {
  return JSON.stringify({ url, name: name || "", at: now });
}

// readTrip: the parked trip while it's live, else null. https only (or a
// local dev server): it becomes a navigation.
export function readTrip(raw, now) {
  let t = null;
  try { t = JSON.parse(raw || "null"); } catch { return null; }
  if (!t || typeof t.url !== "string" || !(now - t.at < TRIP_TTL_MS) || t.at > now + 60000) return null;
  let u;
  try { u = new URL(t.url); } catch { return null; }
  if (u.protocol !== "https:" && !(u.protocol === "http:" && u.hostname === "localhost")) return null;
  // eslint-disable-next-line no-control-regex
  const name = typeof t.name === "string" ? t.name.replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, 60) : "";
  return { url: u.href, name };
}

// owesWayIn: after a save, do only device keys open this list?
export function owesWayIn(keys, livePasskeys = null) {
  return Object.keys(keys || {}).length > 0 && !hasWayInBeyondDevices(keys, livePasskeys);
}

// wayInStep: what the unlocked list should do first.
//   "ask"   the step is owed and still needed
//   "leave" nothing to ask: carry straight on to the space
//   ""      nothing pending; show the list
export function wayInStep({ trip, owed, saved, keys, livePasskeys = null }) {
  if (!trip && !owed) return "";
  if (saved && owesWayIn(keys, livePasskeys)) return "ask";
  return trip ? "leave" : "";
}

// keyKeeper: who would keep a new key here, for the first row's words.
//   "icloud"  Safari on a Mac, and every browser on iPhone and iPad (they all
//             use the system's own sheet)
//   "manager" every other browser that can make one
//   ""        this browser can't (many in-app browsers): phrase only
export function keyKeeper({ ua = "", maxTouchPoints = 0, webauthn = false }) {
  if (!webauthn) return "";
  if (/iphone|ipod|ipad/i.test(ua)) return "icloud";
  if (!/macintosh/i.test(ua)) return "manager";
  if (maxTouchPoints > 1) return "icloud"; // iPadOS asking for the desktop site
  return /safari\//i.test(ua) && !/chrome|chromium|crios|edg|opr\/|firefox|fxios/i.test(ua) ? "icloud" : "manager";
}
