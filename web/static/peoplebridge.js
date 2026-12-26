// 🤖 peoplebridge.js: what Admin asks and tells the server about people, split
// out of shell.js's admin bridge along its section seam. shell.js spreads
// peopleBridge into setSetupBridge; Admin's page (adminpage.js) and its panel
// use it.
//
// The chats' member list only has people you share a chat with. An admin looks
// after everyone, so this reads the whole list. The names in it are sealed
// under the space's key, and opened only here.
import { decrypt, encrypt, openSealed } from "/static/crypto.js";
import { avatarFor } from "/static/avatars.js";
import { createThread, existingDM, openOrCreateDM } from "/static/lazysurfaces.js"; // fetched on first use
import { rosterLabel } from "/static/rosterui.js";
import { session, roster, myUserId, nicknames, instanceKey, tiers, threads, threadKeys, threadName } from "/static/shellstate.js";
import { verbs } from "/static/shellverbs.js";
import { displayNameFor } from "/static/ui.js";
import { createWarnOnce } from "/static/warnonce.js";

// Admin writes authenticate with the member's own device token: the server
// accepts it because their user holds the admin role.
export const adminAuth = () => ({ Authorization: "Bearer " + session.token, "Content-Type": "application/json" });

const opened = new Map(); // a sealed name → the name, so a repaint doesn't open hundreds again
async function openName(blob) {
  if (!blob || !instanceKey) return "";
  if (!opened.has(blob)) {
    try {
      opened.set(blob, await decrypt(instanceKey, blob));
    } catch {
      return "";
    }
  }
  return opened.get(blob);
}

let known = []; // everyone, from the last time they were read
let reading = null; // one read at a time, however many parts of the page ask
let since = 0; // when it set off: after 20 seconds, whoever asks gets a new one
let turn = 0; // so a slow one can't undo what a later one found

// people reads everyone: members, bots, and invites nobody has used. Null when
// it couldn't.
export function people() {
  if (reading && Date.now() - since < 20_000) return reading;
  since = Date.now();
  const mine = ++turn;
  const read = (async () => {
    try {
      const r = await fetch("/api/admin/users", { headers: adminAuth() });
      if (!r.ok) return null;
      const { users } = await r.json();
      const list = await Promise.all(users.map(async (u) => {
        const here = roster.find((e) => e.user_id === u.id);
        const label = (await openName(u.label_blob)) || u.label || (here && here.label) || "";
        return { ...u, label, name: displayNameFor(nicknames[u.id], label) || (u.joined ? "Someone" : ""), me: u.id === myUserId };
      }));
      for (const p of list) p.invitedByName = p.invited_by ? list.find((x) => x.id === p.invited_by)?.name || "a former member" : "";
      if (mine === turn || !known.length) known = list;
      return list;
    } catch {
      return null;
    } finally {
      if (reading === read) reading = null;
    }
  })();
  return (reading = read);
}

// changed: the next read mustn't be one that set off before the change.
async function changed() {
  reading = null;
  await Promise.all([verbs.loadRoster(), verbs.loadThreads()]); // a chat with someone who's gone goes too
  verbs.renderThreadList();
}

const nameOf = (id, gone) => known.find((p) => p.id === id)?.name || (roster.some((e) => e.user_id === id) ? rosterLabel(id) : gone);
const isHere = (id) => known.some((p) => p.id === id) || roster.some((e) => e.user_id === id);

// knownPerson has the key a chat needs to start with someone you share none
// with: they aren't in the member list until it has.
export const knownPerson = (id) => known.find((x) => x.id === id);
// meet puts them in it already, so the new chat has their name. The list can be
// read again at any moment, so nothing should count on finding them there.
export function meet(id) {
  const p = knownPerson(id);
  if (p && p.public_key && !roster.some((e) => e.user_id === id)) roster.push({ user_id: id, label: p.label, public_key: p.public_key, avatar: p.avatar, role: p.role });
}

async function post(id, what, body) {
  try {
    const r = await fetch(`/api/admin/users/${encodeURIComponent(id)}/${what}`, { method: "POST", headers: adminAuth(), body: JSON.stringify(body) });
    if (r.ok) {
      await changed().catch(() => {});
      return "ok";
    }
    if (r.status === 409) return (await r.json()).error || "error";
  } catch {}
  return "error";
}

// Remove, or remove and ban (issue #578): "ok", "last admin", or "error".
// member: true, so it's never taken for cancelling an invite.
const removePerson = (id, ban) => post(id, ban ? "ban" : "remove", { member: true });
export const removeFromSpace = async (id) => (await removePerson(id, false)) === "ok";
export const banFromSpace = async (id) => (await removePerson(id, true)) === "ok";

const send = (path, body) => fetch(path, { method: "POST", headers: adminAuth(), body: JSON.stringify(body) });

// A warning's words travel as an ordinary E2EE DM from THIS admin with a `warn`
// flag inside the ciphertext. The server records only that the rung was used
// (the audit entry), never what was said. It's posted, not put on the
// websocket, because a post is answered: the page has to know whether it went.
const warnings = createWarnOnce({
  storage: { getItem: (k) => sessionStorage.getItem(k), setItem: (k, v) => sessionStorage.setItem(k, v) },
  seal: async (uid, text) => {
    meet(uid);
    const dm = existingDM(uid), thread = dm ? dm.id : await createThread([uid], { group: false });
    if (!threadKeys[thread]) await verbs.loadThreads();
    const key = threadKeys[thread];
    return key ? { thread, blob: await encrypt(key, { name: session.name || "", uid: myUserId, ts: Date.now(), text, warn: true }) } : null;
  },
  send: async ({ thread, blob }) => {
    const r = await send("/api/messages?token=" + encodeURIComponent(session.token), { thread_id: thread, blob }).catch(() => null);
    return r?.ok ? "sent" : r && r.status < 500 ? "refused" : "unknown";
  },
  there: async ({ thread, blob }) => {
    try {
      const r = await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(thread)}&limit=200`);
      return r.ok ? (await r.json()).messages.some((m) => m.blob === blob) : null;
    } catch {
      return null;
    }
  },
  record: async (uid, report) => (await send("/api/admin/warn", { user_id: uid, report_id: report })).ok,
});

export const peopleBridge = {
  people,
  nameOf,
  photoOf: (p) => avatarFor(p.id, { avatar: p.avatar, label: p.label }),
  // "ok", "last admin", "not joined", or "error".
  setAdmin: (id, admin) => post(id, "role", { role: admin ? "admin" : "member" }),
  removePerson,
  removeFromSpace,
  banFromSpace,
  // An invite nobody has used. The server refuses if they've joined meanwhile.
  cancelInvite: async (id) => (await post(id, "remove", { member: false })) === "ok",
  // Whether this admin can make them a new link: an invite into somebody
  // else's chat can only be sent again from there.
  canResend: (p) => !p.pending_dm || !!existingDM(p.id),
  // False when they aren't taking messages.
  messagePerson: (id) => {
    meet(id);
    return openOrCreateDM(id);
  },
  // The levels, and who's in each.
  levels: async () => {
    await verbs.loadTiers();
    return tiers.map((t) => ({ id: t.id, name: t.name, members: t.members || [], paying: t.paying || [] }));
  },
  // Reports and the audit log (issue #578). The Admin app is pure UI;
  // everything key- or name-shaped happens here. Each report's content is
  // sealed to THIS admin's key, and opening it here is the only place it ever
  // becomes words.
  reports: async () => {
    try {
      const [r] = await Promise.all([fetch("/api/admin/reports", { headers: adminAuth() }), people()]);
      if (!r.ok) return null;
      const { reports } = await r.json();
      for (const rep of reports) {
        rep.reporter_name = nameOf(rep.reporter_id, "A former member");
        rep.reported_name = nameOf(rep.reported_id, "A former member");
        rep.resolved_name = rep.resolved_by ? nameOf(rep.resolved_by, "an admin") : "";
        rep.thread_name = rep.thread_id ? threadName[rep.thread_id] || "" : "";
        // The chat it's about, when it's a group this admin is in too: only
        // someone in a group can take somebody else out of it.
        const group = threads.find((t) => t.id === rep.thread_id && t.kind === "group");
        rep.group_name = group ? threadName[group.id] || "" : "";
        rep.in_group = !!group && (group.members || []).includes(rep.reported_id);
        rep.invited_by_name = rep.invited_by ? nameOf(rep.invited_by, "a former member") : "";
        rep.reported_gone = !isHere(rep.reported_id);
        if (rep.blob && session.userPriv) {
          try {
            rep.content = await openSealed(rep.blob, session.userPriv);
          } catch {
            rep.content = null; // wasn't sealed to me at filing time, for whatever reason
          }
        }
        delete rep.blob;
      }
      return reports;
    } catch {
      return null;
    }
  },
  // True once the warning has gone and been written down (warnonce.js).
  warnUser: warnings.warn,
  // What it was closed as, or false. One whose warning has gone isn't closed as
  // "nothing needed", whichever button did it.
  resolveReport: async (id, action) => {
    const as = action === "dismissed" && warnings.sent(id) ? "warned" : action;
    try {
      if (as === "warned") await warnings.finish(id);
      const r = await send(`/api/admin/reports/${encodeURIComponent(id)}/resolve`, { action: as });
      if (r.ok) warnings.closed(id);
      return r.ok && as;
    } catch {
      return false;
    }
  },
  audit: async (before) => {
    try {
      const [r] = await Promise.all([fetch(`/api/admin/audit${before ? `?before=${encodeURIComponent(before)}` : ""}`, { headers: adminAuth() }), people()]);
      if (!r.ok) return null;
      const { entries } = await r.json();
      for (const e of entries) {
        e.actor_name = e.actor_id === "console" ? "Admin console" : nameOf(e.actor_id, "A former admin");
        e.subject_name = e.subject_id ? nameOf(e.subject_id, "a former member") : "";
      }
      return entries;
    } catch {
      return null;
    }
  },
};
