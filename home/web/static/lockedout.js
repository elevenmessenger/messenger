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
import { filledIn } from "./savedmerge.js";

// How long home keeps the old list (heldBlobKeep in startfresh.go).
export const HELD_MS = 30 * 24 * 60 * 60 * 1000;
// This browser has already looked at the held list of the fresh start at <ms>.
// It was "home_held_seen" while a look could leave a space's key behind, so a
// browser that looked then looks once more.
export const HELD_SEEN_KEY = "home_held_seen_2";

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

// laterFresh: the later fresh start of two copies of the list, so that saving
// over somebody else's save loses neither.
export function laterFresh(a, b) {
  const at = Math.max(freshAt(a), freshAt(b));
  return at ? { at } : undefined;
}

// withHeldFrom: an account that had started fresh is being combined into this
// one, and home hands its old lists over with it. Only a date in the list says to
// look for them, so this puts it there. heldAt is home's, in seconds: when the
// newest of them was set aside. The date always changes, even when this account
// started fresh more recently itself: a browser that has already looked for the
// date it knows has to look again.
export function withHeldFrom(obj, heldAt) {
  if (!(heldAt > 0)) return obj;
  const own = freshAt(obj), theirs = heldAt * 1000;
  return { ...obj, fresh: { at: own < theirs ? theirs : own + 1 } };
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

// The spaces a list says are gone. One that's on the list too isn't.
function goneFrom({ servers, removed }) {
  const on = new Set((servers || []).map((s) => s && s.url));
  return (removed || []).filter((t) => t && t.url && !on.has(t.url)).map((t) => t.url);
}

// heldSpaces: the spaces in several old lists, newest list first. Someone may
// have started fresh twice. The newest copy of a space wins, but one without a
// key takes the key an older copy has (savedmerge.js). A space that a newer list
// says was removed stays removed.
export function heldSpaces(lists) {
  const found = new Map(), gone = new Set();
  for (const old of lists) {
    for (const s of old.servers || []) {
      if (!s || !s.url || gone.has(s.url)) continue;
      found.set(s.url, found.has(s.url) ? filledIn(found.get(s.url), s) : s);
    }
    for (const url of goneFrom(old)) gone.add(url);
  }
  return { servers: [...found.values()] };
}

// mergeHeld puts the old list's spaces on the new one. What the person has now
// wins: a space they rejoined keeps its new membership, one they removed since
// stays removed, and one the new list has only the address of gets its key back,
// where and as it is. Home deletes the old list, so a key left there is lost.
// Returns { obj, added, back }: the new list, how many spaces came back or got
// their key, and those entries. It never changes its input.
export function mergeHeld(obj, held) {
  const servers = obj.servers || [], old = ((held && held.servers) || []).filter((s) => s && s.url);
  const oldBy = new Map(old.map((s) => [s.url, s]));
  const next = servers.map((s) => filledIn(s, oldBy.get(s.url)));
  const have = new Set([...servers, ...(obj.removed || [])].map((s) => s.url));
  const missing = old.filter((s) => !have.has(s.url));
  const back = [...next.filter((s, i) => s !== servers[i]), ...missing];
  return { obj: back.length ? { ...obj, servers: [...next, ...missing] } : obj, added: back.length, back };
}
