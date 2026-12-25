// 🤖 comeback.js: loading the page again, or the part of it that's missing, when
// the connection comes back or there's a newer version. shell.js's half; the
// waiting itself is in web/pages/index.html, because it has to work when none
// of the scripts have arrived.
import { anyComposerHasText } from "/static/composer.js";

// The frontend build this page loaded with (server-injected into the HTML).
const APP_VERSION = (document.querySelector('meta[name="app-version"]') || {}).content || "";

// True when a composer holds unsent text — reload paths check this so picking up
// an update never eats someone's draft. Covers every mounted chat-app composer
// (Split view shows two).
export function hasUnsentDraft() {
  // The chat composer(s) live behind the composer.js facade — Split view can
  // mount two, and the rich backend isn't a textarea. Same semantics as the
  // old DOM query: only MOUNTED composers block (parked panes never did).
  return anyComposerHasText();
}

// On returning to the app, ask the server for the current build hash; if it shipped
// a newer frontend, reload to pick it up — unless that would clobber an unsent draft.
let updateChecking = false;
export async function checkForUpdate() {
  if (!APP_VERSION || updateChecking) return;
  updateChecking = true;
  try {
    const r = await fetch("/api/version", { cache: "no-store" });
    if (r.ok) {
      const v = (await r.json()).version;
      if (v && v !== APP_VERSION && !hasUnsentDraft()) location.reload();
    }
  } catch {
  } finally {
    updateChecking = false;
  }
}

// reachable resolves once the space answers. A page inside the iPhone or Mac app
// has no such thing, and never resolves: the app loads it again itself.
const reachable = () => (window.__reachable ? window.__reachable() : new Promise(() => {}));

// openLater: a chat's messages couldn't be fetched. again() is called once the
// space answers. opening is a number for this one opening, so that a fault that
// isn't the connection is tried a few times, further and further apart, and left.
let last = { opening: null, tries: 0 };
export async function openLater(opening, again) {
  if (last.opening !== opening) last = { opening, tries: 0 };
  const n = last.tries++;
  if (n >= 5) return;
  await new Promise((r) => setTimeout(r, n * 2000));
  await reachable();
  again();
}

// The chats couldn't be loaded, so there's nothing on screen to lose.
export const startAgain = () => window.__startAgain && window.__startAgain();
// They could, so the next time they can't is the first again.
export function started() {
  try { sessionStorage.removeItem("lchat_started_again"); } catch {}
}

// Some of what's loaded at the start can be missing without stopping the rest:
// people's own apps, access levels, the space's apps. Each of those loaders
// answers false when it couldn't reach the space. orLater keeps it for later.
const missing = new Set();
export async function orLater(load) {
  if ((await load()) === false) missing.add(load);
}
// fetchMissing gets them once the space answers, in the order they were first
// asked for, and then calls done. It gives up after a few tries that failed
// although the space was answering.
export async function fetchMissing(done) {
  if (!missing.size) return;
  for (let tries = 0; missing.size && tries < 5; tries++) {
    await reachable();
    const again = [...missing];
    missing.clear();
    for (const load of again) await orLater(load);
  }
  try { await done(); } catch (e) { console.error("drawing what was missing:", e); }
}
