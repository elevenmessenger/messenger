// 🤖 lockedout.js: the decisions behind "I don't have another device" and
// Start fresh, as pure functions (Node-tested: home/test/lockedout.test.mjs).
// The screens are homelockedout.js, loaded only when someone needs them; the
// server half is home/startfresh.go.
//
// Start fresh gives a signed-in account whose list nothing can open a new,
// empty list under a new phrase. The old locked list is held for 30 days, and
// a device or a saved key that still opens it brings its spaces back by itself.
import { hasWayInBeyondDevices, keyEntryKind } from "./devicekey.js";
import { PHRASE_ENTRY } from "./phrase.js";

// How long home keeps the old list (heldBlobKeep in startfresh.go).
export const HELD_MS = 30 * 24 * 60 * 60 * 1000;
// This browser has already looked at the held list of the fresh start at <ms>.
export const HELD_SEEN_KEY = "home_held_seen";

// waysBack: what someone without another device can still use. keys is the
// locked list's keys map and anchors the account's sign-in methods; null means
// we couldn't read it. Start fresh is offered only when we KNOW nothing they
// still have opens the list, never because a read failed. `lost`: a phrase is
// the only thing that opens it, so someone who has lost theirs can say so and
// start fresh too (the new phrase replaces the old one). `device`: some device
// still holds a key to the list. `tried`, the passkeys whose key didn't open it
// here, comes back as true when that's every passkey with a key to it. Then they
// don't stand in the way of starting fresh: they may work somewhere this person
// can't get to. The screen says to try there first, and a key that turns up
// within the 30 days brings the old list back (heldlist.js).
export function waysBack({ keys, anchors, webauthn = true, tried = [] }) {
  if (!keys || !anchors) return { phrase: false, passkey: false, device: false, fresh: false, lost: false, tried: false };
  const live = anchors.filter((a) => a.kind === "passkey").map((a) => a.id);
  // A phrase needs both halves: the server signs it in, the wrap opens the list.
  const phrase = anchors.some((a) => a.kind === "phrase") && !!keys[PHRASE_ENTRY];
  const passkeys = Object.keys(keys).filter((k) => keyEntryKind(k) === "passkey" && live.includes(k));
  const { [PHRASE_ENTRY]: _half, ...rest } = keys;
  const allTried = passkeys.length > 0 && passkeys.every((k) => tried.includes(k));
  const nothingElse = !hasWayInBeyondDevices(rest, allTried ? [] : live);
  return {
    phrase,
    passkey: passkeys.length > 0 && webauthn,
    device: Object.keys(keys).some((k) => keyEntryKind(k) === "device"),
    fresh: !phrase && nothingElse,
    lost: phrase && nothingElse,
    tried: allTried,
  };
}

// freshList is the new list Start fresh saves. `fresh` rides inside the
// encrypted list, so any of the person's devices knows to say "rejoin your
// spaces" and to look for the old list; home only knows that it happened.
export function freshList(now) {
  return { v: 1, servers: [], fresh: { at: now } };
}
function freshAt(obj) {
  const at = obj && obj.fresh && obj.fresh.at;
  return typeof at === "number" && at > 0 ? at : 0;
}

// rejoinDue: they started fresh and nothing has come back yet.
export function rejoinDue(obj) {
  return freshAt(obj) > 0 && !(obj.servers || []).length;
}

// heldKept: may home still have the old list?
export function heldKept(obj, now) {
  const at = freshAt(obj);
  return at > 0 && now - at < HELD_MS;
}

// heldDue: …and has this browser not looked yet? Returns the mark to remember
// once it has, or "".
export function heldDue(obj, seen, now) {
  const at = String(freshAt(obj));
  return heldKept(obj, now) && seen !== at ? at : "";
}

// heldSpaces: the spaces in several old lists, newest list first. Someone may
// have started fresh twice. The newest copy of a space wins, and one that a newer
// list says was removed stays removed.
export function heldSpaces(lists) {
  const seen = new Set(), servers = [];
  for (const old of lists) {
    for (const s of old.servers || []) {
      if (!s || !s.url || seen.has(s.url)) continue;
      seen.add(s.url);
      servers.push(s);
    }
    for (const t of old.removed || []) if (t && t.url) seen.add(t.url);
  }
  return { servers };
}

// mergeHeld adds the old list's spaces to the new one. What the person has now
// wins: a space they rejoined keeps its new membership, and one they removed
// since stays removed. Returns { obj, added }, never changing its input.
export function mergeHeld(obj, held) {
  const have = new Set([...(obj.servers || []), ...(obj.removed || [])].map((s) => s.url));
  const back = ((held && held.servers) || []).filter((s) => s && s.url && !have.has(s.url));
  return { obj: back.length ? { ...obj, servers: [...(obj.servers || []), ...back] } : obj, added: back.length };
}
