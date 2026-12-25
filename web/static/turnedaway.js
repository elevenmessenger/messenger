// 🤖 A space that no longer accepts this browser: how we know, and the one line
// that says so (docs/accounts-and-recovery.md § When a space signs someone out).
//
// Only the space's own answer counts. A dropped connection, a space that's
// asleep or broken, and a refusal from anything in between all look like a
// socket that won't open, so when it won't, we ask. Anything but a plain "not
// a member" changes nothing, and the page goes on reconnecting.

import { verbs } from "./shellverbs.js";
import { listedToken, storedSession, useListedToken } from "./owntoken.js";

export const TURNED_AWAY = "This space has signed you out. To come back, ask one of its admins for a new invite.";

const WAIT_MS = 8000;
const AGAIN_MS = 60_000; // how often to ask once it has said no

// reading is what an answer from /api/me says about the token asked with, pure.
export function reading(status, body) {
  if (status === 403 && body && body.error === "not a member") return "refused";
  return status === 200 && body && body.user_id ? "member" : "unknown";
}

// nextStep, pure: the space refused `mine`, the token this page is using.
// stored: the session this browser holds now. listed: what the space says of
// the saved list's token, if this browser knows another one ("" when it doesn't).
// embedded: a page inside the iPhone or Mac app. The app hands it its token, and
// nothing is stored, so loading again would only be refused again, for ever.
export function nextStep({ mine, stored, listed, embedded }) {
  if (embedded) return "say"; // seen only where a composer would be
  // Another tab signed out, or joined again: this page is only out of date.
  if (!stored || stored.token !== mine) return "reload";
  if (listed === "member") return "adopt"; // the same key, and a token that works
  return listed === "unknown" ? "wait" : "say";
}

async function ask(token) {
  try {
    const res = await fetch(`/api/me?token=${encodeURIComponent(token)}`, { cache: "no-store", signal: AbortSignal.timeout(WAIT_MS) });
    return reading(res.status, await res.json());
  } catch { return "unknown"; }
}

let away = false, looking = null;
export const turnedAway = () => away;

// checkAccess asks the space whether this page's token is still welcome. True
// when it isn't, or when the page is on its way to being loaded again.
export function checkAccess(mine) {
  return (looking ||= look(mine).finally(() => { looking = null; }));
}

async function look(mine) {
  const said = await ask(mine);
  if (said === "unknown") return away;
  if (said === "member") {
    if (away) location.reload(); // it had something wrong, and has put it right
    return away;
  }
  const other = listedToken(mine);
  const step = nextStep({ mine, stored: storedSession(), listed: other ? await ask(other) : "", embedded: !!window.__lchatEmbed });
  if (step === "adopt") useListedToken(mine);
  if (step === "adopt" || step === "reload") { location.reload(); return true; }
  if (step === "say" && !away) {
    away = true;
    paintTurnedAway();
    verbs.closeAdmin(); // the line is with the chats
    if (document.getElementById("app-pane")) verbs.renderActiveSurfaces(); // the open chat's composer makes way
    setInterval(() => { if (!document.hidden) checkAccess(mine); }, AGAIN_MS);
    document.addEventListener("visibilitychange", () => { if (!document.hidden) checkAccess(mine); });
  }
  return away;
}

// paintTurnedAway puts the line above the space's chats. In a chat it takes the
// composer's place (closedbar.js); a wide window, where both would show, only
// has that one (style.css).
export function paintTurnedAway() {
  const line = document.getElementById("signed-out-line");
  if (!away || !line) return;
  document.body.classList.add("turned-away");
  showConnStatus("");
  line.textContent = TURNED_AWAY;
  line.classList.remove("hidden");
}

// Show (or hide, with "") the floating connection-status pill.
export function showConnStatus(text) {
  const el = document.getElementById("conn-status");
  if (!el) return;
  el.textContent = text || "Reconnecting…";
  el.classList.toggle("hidden", !text || away);
}
