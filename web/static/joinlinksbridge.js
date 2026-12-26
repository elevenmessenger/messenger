// 🤖 The Admin panel's join-link calls (docs/open-join-links.md), split out of
// shell.js's admin bridge along its section seam. shell.js spreads the result
// into setSetupBridge; Admin's page (adminlinkspage.js) and its panel
// (adminpanel-joinlinks.js) use it.
//
// Links are plain policy rows; their URL is built here because only a
// member's device holds the branding key a sealed space's links must carry.
// Each request's intro is sealed to THIS admin's key and opened only here.
import { wrapThreadKey, openSealed } from "/static/crypto.js";
import { joinLinkURL } from "/static/knock.js";
import { openOrCreateDM } from "/static/lazysurfaces.js"; // fetched on first use
import { meet } from "/static/peoplebridge.js";
import { spaceKey } from "/static/sealedbranding.js";
import { session, brandingB, threads, threadName } from "/static/shellstate.js";

export function joinLinksBridge({ adminAuth, loadThreads, people }) {
  const post = async (path, body) => {
    try {
      const r = await fetch(path, { method: "POST", headers: adminAuth(), body: body === undefined ? undefined : JSON.stringify(body) });
      return r;
    } catch {
      return null;
    }
  };
  const madeID = async (r, id = "") => (r && r.ok ? (await r.json().catch(() => ({}))).id || id : "");
  return {
    // Everything the section paints: the live links, who came in through one
    // lately (named here, since names are sealed), whether
    // "anyone with the link" is possible here, the paid seats, and the
    // groups everyone joins (decrypted here, for the open-mode warning).
    joinLinks: async () => {
      let out;
      try {
        const r = await fetch("/api/admin/join-links", { headers: adminAuth() });
        if (!r.ok) return null;
        out = await r.json();
      } catch {
        return null;
      }
      const [here] = await Promise.all([people(), loadThreads().catch(() => {})]);
      return {
        links: out.links
          .filter((l) => !l.revoked_at)
          .map((l) => ({ ...l, url: joinLinkURL(location.origin, l.id, brandingB || "") })),
        recent: (out.recent || []).map((j) => ({ ...j, name: (here || []).find((p) => p.id === j.user_id)?.label || "" })),
        autoBlocked: out.auto_blocked || "",
        seats: out.seats || null,
        defaultGroups: threads
          .filter((t) => t.kind === "group" && t.default_join)
          .map((t) => threadName[t.id])
          .filter(Boolean),
      };
    },
    // "Say welcome": the admin's DM with someone who just came in (their tap,
    // so moving to the chat is fine).
    sayWelcome: (uid) => {
      meet(uid);
      return openOrCreateDM(uid);
    },
    // The new link's id, or nothing if it couldn't be made.
    createJoinLink: async (policy) => madeID(await post("/api/admin/join-links", policy)),
    // Returns "" on success, or the server's refusal ("no_bot") / "error".
    updateJoinLink: async (id, patch) => {
      const r = await post(`/api/admin/join-links/${encodeURIComponent(id)}`, patch);
      if (r && r.ok) return "";
      if (r && r.status === 409) return (await r.json().catch(() => ({}))).error || "error";
      return "error";
    },
    // verb: "revoke" (the link stops working for good) or "rotate" (a fresh
    // URL replaces it, same label and limits). The id it has now, or nothing
    // if it couldn't be done.
    joinLinkAction: async (id, verb) => madeID(await post(`/api/admin/join-links/${encodeURIComponent(id)}/${verb}`), id),
    joinRequests: async () => {
      try {
        const r = await fetch("/api/admin/join-requests", { headers: adminAuth() });
        if (!r.ok) return null;
        const { requests } = await r.json();
        for (const q of requests) {
          q.intro = null;
          if (q.blob && session.userPriv) {
            try {
              q.intro = await openSealed(q.blob, session.userPriv);
            } catch {} // sealed before this admin was one; the row says so
          }
          delete q.blob;
        }
        return requests;
      } catch {
        return null;
      }
    },
    // verb: "approve" or "decline". On approve, this admin wraps the space key
    // to the new member at once: holders only grant to their own connections,
    // and someone let in from a link may share no thread with anyone yet. The
    // key is the one the server just published for that member (the same
    // trust the roster grant path places in it), and it's this admin's own
    // decision that names them. Best-effort: their nudge covers a miss.
    decideJoinRequest: async (id, verb) => {
      const r = await post(`/api/admin/join-requests/${encodeURIComponent(id)}/${verb}`);
      if (!r || !r.ok) return false;
      if (verb === "approve") {
        try {
          const { user_id, public_key } = await r.json();
          const space = await spaceKey(); // as it is now, not as it was when this page was loaded
          if (space && user_id && public_key) {
            await fetch("/api/instance-key", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ token: session.token, grants: [{ user_id, wrapped: await wrapThreadKey(space.b64, public_key) }] }),
            });
          }
        } catch {}
      }
      return true;
    },
  };
}
