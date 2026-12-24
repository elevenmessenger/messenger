// 🤖 savedmerge.js: putting two copies of the saved list together. Pure, so it
// runs under Node (home/test/savedmerge.test.mjs).
//
// The rule that matters: an entry without a key never replaces one that has
// one. The list holds the only copy of a person's key to a space, and a tab
// that was open before the space was set up still holds a bare address for it.
// So the key always comes from a copy that has it, while what the person did in
// this tab (a star, the order, an archive, a removal) still counts.
import { sameKeys, seedConflict } from "./pqcarry.js";
import { mergeRemoved, partitionArchived, spaceName } from "./serverlist.js";

export function hasKey(entry) {
  const c = entry && entry.credentials;
  return !!(c && c.token && c.userPriv);
}

// keyed joins two copies of one space's entry. `first` wins, unless only
// `second` has a key. A name is never lost to a copy without one, and a space
// that has its key is done with its setup link.
export function keyed(first, second) {
  if (!first || !second) return first || second;
  const [win, rest] = hasKey(first) || !hasKey(second) ? [first, second] : [second, first];
  const out = { ...rest, ...win };
  const name = spaceName(win) || spaceName(rest);
  if (name) out.name = name;
  if (hasKey(out)) { delete out.setup; delete out.setupAt; }
  return out;
}

// placed: `entry`, starred and archived as `like` is.
export function placed(entry, like) {
  const out = { ...entry };
  for (const flag of ["starred", "archived"]) {
    if (like && like[flag]) out[flag] = true; else delete out[flag];
  }
  return out;
}

// filledIn: `entry` as the person has it, with the key an older copy of the same
// space holds. One that has its own key, or an older copy without one, changes
// nothing.
export function filledIn(entry, older) {
  if (hasKey(entry) || !hasKey(older)) return entry;
  const out = placed(keyed(older, entry), entry), name = spaceName(entry);
  if (name) out.name = name;
  return out;
}

// asksFirst: a space's save would put another key over the one on the list, so
// the person has to say it may. Not for the very same key from another of their
// browsers: each has a token of its own, and that's all that differs.
export function asksFirst(saved, entry) {
  if (!hasKey(saved) || !hasKey(entry)) return false;
  if (sameKeys(saved, entry)) return false;
  const id = (e) => JSON.stringify(["token", "userPub", "userPriv"].map((k) => e.credentials[k] || ""));
  return id(saved) !== id(entry) || seedConflict(saved, entry);
}

// withEnrolled puts a space's own save on the list, in place: the new key, with
// the name, star and archive the person already had for it. If it's the same key
// with another token, only the token changes. It comes from a browser that's
// using the space now, and the one on the list may have been signed out. If it
// wasn't, it goes on working for whoever has it.
export function withEnrolled(servers, entry) {
  const list = servers || [], saved = list.find((s) => s.url === entry.url);
  if (!saved) return [...list, entry];
  if (hasKey(saved) && hasKey(entry) && sameKeys(saved, entry) && saved.credentials.token !== entry.credentials.token) {
    const renewed = { ...saved, credentials: { ...saved.credentials, token: entry.credentials.token } };
    return list.map((s) => (s === saved ? placed(keyed(renewed, entry), saved) : s));
  }
  return list.map((s) => (s === saved ? placed(keyed(entry, saved), saved) : s));
}

// withStub puts a space that has no key yet on the list. One that's already
// there with its key is left as it is.
export function withStub(servers, stub) {
  const list = servers || [], saved = list.find((s) => s.url === stub.url);
  if (!saved) return [...list, stub];
  return hasKey(saved) ? list : list.map((s) => (s === saved ? { ...s, ...stub } : s));
}

// mergeSaved is what a tab saves when somebody else saved first. `theirs` is
// the list as it's saved now, `ours` this tab's, and `was` the servers this tab
// last loaded or saved, which tells what the person changed here from what is
// only out of date. Keys and names come from the saved list; stars, archives
// and the order from here if they were changed here. A removal made here
// stands; one made elsewhere loses to a space still on this tab's list.
// Returns { servers, removed }.
export function mergeSaved({ theirs, ours, was }) {
  const saved = theirs.servers || [], mine = ours.servers || [];
  const by = (list) => new Map((list || []).map((s) => [s.url, s]));
  const savedBy = by(saved), mineBy = by(mine), wasBy = by(was);
  const join = (url) => {
    const s = savedBy.get(url), m = mineBy.get(url), w = wasBy.get(url);
    if (!s || !m) return s || m;
    const like = {};
    for (const flag of ["starred", "archived"]) like[flag] = w && !!w[flag] === !!m[flag] ? s[flag] : m[flag];
    return placed(hasKey(s) ? keyed(s, m) : keyed(m, s), like);
  };
  const urls = (list, other) => list.filter((s) => other.has(s.url)).map((s) => s.url).join("\n");
  const moved = !was || urls(mine, wasBy) !== urls(was, mineBy);
  const order = new Set((moved ? [...mine, ...saved] : [...saved, ...mine]).map((s) => s.url));
  const removed = mergeRemoved(theirs.removed, ours.removed).filter((t) => !mineBy.has(t.url));
  const gone = new Set(removed.map((t) => t.url));
  const { active, archived } = partitionArchived([...order].filter((url) => !gone.has(url)).map(join));
  return { servers: [...active, ...archived], removed };
}
