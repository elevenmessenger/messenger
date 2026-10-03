// 🤖 Which home server this space sends its person to — for signing in,
// saving their access (backup.js launchEnrol) and getting back in
// (launchRestore). The default is the instance's configured one
// (window.__homeOrigin, from LCHAT_HOME_ORIGIN); a joiner who chose "Sign in
// somewhere else" on the invite's sign-in card came back from a different
// home, and that choice is remembered HERE, per space, in this browser
// (docs/onboarding-and-home-server.md § Sign-in-first invites).
//
// Pure helpers first (Node-tested: test/homeorigin.test.mjs), then the two
// thin storage wrappers the pages call.

export const HOME_OVERRIDE_KEY = "lchat_home_origin";

// validHomeOrigin: a bare https origin, or "" — never a path, query,
// fragment or credentials, so a remembered value can only ever point the
// person at the ROOT of another sign-in page (http is allowed for local dev
// hosts only, matching joinreturn.js on the home side).
export function validHomeOrigin(s) {
  if (typeof s !== "string" || !s) return "";
  let u;
  try { u = new URL(s); } catch { return ""; }
  const local = u.hostname === "localhost" || u.hostname === "127.0.0.1";
  if (u.protocol !== "https:" && !(u.protocol === "http:" && local)) return "";
  if (u.username || u.password || u.search || u.hash) return "";
  if (u.pathname !== "/" && u.pathname !== "") return "";
  return u.origin;
}

// pickHomeOrigin: a valid remembered choice wins, else the configured
// default ("" on a self-host with no home server).
export function pickHomeOrigin(stored, fallback) {
  return validHomeOrigin(stored) || (typeof fallback === "string" ? fallback : "");
}

// homeOrigin is what every "go to your sign-in page" door on this space
// should use. The configured default only counts when the page was actually
// substituted (a dev page serves the raw "__HOME_ORIGIN__").
export function homeOrigin() {
  let stored = "";
  try { stored = localStorage.getItem(HOME_OVERRIDE_KEY) || ""; } catch { /* no storage — the default */ }
  const def = typeof window !== "undefined" && typeof window.__homeOrigin === "string" &&
    window.__homeOrigin.startsWith("http") ? window.__homeOrigin : "";
  return pickHomeOrigin(stored, def);
}

// rememberHomeOrigin records the home a sign-in round trip came back from.
// Coming back from the default clears any earlier override, so switching
// back is just signing in there again.
export function rememberHomeOrigin(origin) {
  const o = validHomeOrigin(origin);
  if (!o) return;
  try {
    const def = validHomeOrigin(window.__homeOrigin || "");
    if (o === def) localStorage.removeItem(HOME_OVERRIDE_KEY);
    else localStorage.setItem(HOME_OVERRIDE_KEY, o);
  } catch { /* no storage — the default stays */ }
}

// isHomeOverridden: true when this space was told to use a home other than
// its configured one. The enrolment poll can't reach such a home (the page
// CSP pins connect-src to the configured origin), so it stands down.
export function isHomeOverridden() {
  const def = typeof window !== "undefined" ? validHomeOrigin(window.__homeOrigin || "") : "";
  const cur = homeOrigin();
  return !!cur && cur !== def;
}
