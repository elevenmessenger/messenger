// 🤖 invitebinds.js: key transparency, verify-before-wrap (advisory, #573).
//
// The inviter is the one member who holds T for a joiner, so only they can
// check the bind-MAC. Each invitee's bind key is kept here from the moment the
// link is made, and once they've joined and published a key, the roster's key
// has to be the one THEY published, not a substitute the server slipped in.
// Advisory by design (Paul's call): a mismatch is told to the caller, which
// raises the banner, and never blocks a wrap. No bind-MAC at all (a pre-KT
// member) is "unverified", not an alarm.
//
// Only 1:1 single-use links are kept: their T is known to exactly the inviter
// and the joiner, so the MAC is unforgeable. Reusable admin and cohort invites
// share T among everyone who has the link, so their bind-MAC proves nothing.
// NEVER call rememberInviteBindKey for those.
//
// A link can be sent again, and every one that was sent still works, so there
// can be several keys for a person and any of them will do. This browser only
// knows the links it made itself.
import { verifyBindMac } from "./crypto.js";

const KEPT = "lchat_invite_binds"; // { user id: key, or [keys] oldest first }
const PEOPLE_MAX = 500;
const LINKS_MAX = 10; // for one person

function load() {
  try {
    return JSON.parse(localStorage.getItem(KEPT) || "{}") || {};
  } catch {
    return {};
  }
}
const save = (m) => localStorage.setItem(KEPT, JSON.stringify(m));
// keysFor reads one person's: a lone key is a plain string, as it always was.
const keysFor = (kept) => (Array.isArray(kept) ? kept : [kept]).filter((k) => typeof k === "string" && k);

export function rememberInviteBindKey(uid, bindKey) {
  if (!uid || !bindKey) return;
  const m = load();
  const keys = [...keysFor(m[uid]).filter((k) => k !== bindKey), bindKey].slice(-LINKS_MAX);
  m[uid] = keys.length > 1 ? keys : bindKey;
  save(m);
}

// verifyInviteBindings checks everyone this browser invited against the roster.
// checked(uid, their key, ok) is called for each who has published one, ok being
// false when it isn't the one they set up with. It resolves to how many have a
// key and no MAC, or null when nobody was invited.
export async function verifyInviteBindings(roster, checked) {
  const m = load();
  const uids = Object.keys(m);
  if (!uids.length) return null;
  let unverified = 0;
  const gone = [];
  for (const uid of uids) {
    const e = roster.find((x) => x.user_id === uid);
    if (!e) {
      gone.push(uid); // removed: their keys go too
      continue;
    }
    // The keys stay as long as the member does, and are checked on EVERY roster
    // load, NOT once: a compromised server can substitute the key at any later
    // wrap (a new group, a tier re-key), so a one-shot check would miss it.
    if (!e.public_key) continue; // hasn't published a key yet: check next time
    if (!e.bind_mac) {
      // Keyed but no MAC. Benign during rollout (a pre-KT joiner), but for
      // someone WE invited post-rollout it's a possible downgrade: counted for
      // /integrity, with no banner (rollout would be too noisy).
      unverified++;
      await checked(uid, e.public_key, true);
      continue;
    }
    let ok = false;
    for (const key of keysFor(m[uid])) {
      if ((ok = await verifyBindMac(key, e.public_key, e.bind_mac))) break;
    }
    await checked(uid, e.public_key, ok);
  }
  // Read again: a link may have been made while the MACs were being checked.
  const now = load();
  for (const uid of gone) delete now[uid];
  // Hard backstop on growth (an object keeps insertion order: drop the oldest).
  for (const uid of Object.keys(now).slice(0, -PEOPLE_MAX)) delete now[uid];
  save(now);
  return unverified;
}
