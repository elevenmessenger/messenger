// Pure helpers for the pre-join sign-in return (the signup-first join flow):
// a join page sends its visitor here with #joinret=<url>, and once signed in
// the first vault render sends them straight back. These helpers are the
// guard on that redirect — Node-tested (home/test/joinreturn.test.mjs).
//
// 🤖 Sign-in-first invites (docs/onboarding-and-home-server.md § Sign-in-first
// invites) added three things, all here so they stay testable:
//   - the invite CONTEXT beside the return URL (&jn=<space name>&ji=<photo>):
//     display-only, untrusted, capped — it paints "Join <name>" and nothing
//     else ever reads it;
//   - the MARKS added on the way back (withReturnMarks): anon=1 / key=1 /
//     home=<this origin> — the space trusts them only behind its own nonce;
//   - "Sign in somewhere else": validAltHome + forwardJoinURL hand the same
//     return to another home server the person names.
// 🤖 Contract v3 (join_return: 3) adds the one shared "How should <space>
// see you?" step (onboarding flow 2; docs/open-join-links.md): the space asks
// for it with &jp=1 (and &jq=1 for a note to its admins, on a join-link
// request), and the answer rides back in the return URL's #fragment
// (withReturnMarks profile) — never the query, so no server logs it.

// A sign-in should take minutes; an hour-old return intent is abandoned, and
// honouring it would teleport a later sign-in in this tab somewhere unexpected.
const MAX_AGE_MS = 60 * 60 * 1000;

// Caps for the display context. The space side caps too; this side never
// trusts that it did.
const NAME_MAX = 60;
const ICON_MAX = 24000;

// parseJoinReturn pulls the return URL out of "#joinret=<encoded url>[&…]".
// The URL is percent-encoded, so its own & and # can't end it early.
export function parseJoinReturn(hash) {
  const m = /^#joinret=([^&]+)/.exec(hash || "");
  if (!m) return "";
  try { return decodeURIComponent(m[1]); } catch { return ""; }
}

// parseJoinContext: the return URL plus its display context, or null when
// there's no (decodable) return at all. A bad name/icon just drops out.
export function parseJoinContext(hash) {
  const url = parseJoinReturn(hash);
  if (!url) return null;
  const rest = (hash || "").replace(/^#joinret=[^&]+/, "").replace(/^&/, "");
  let q;
  try { q = new URLSearchParams(rest); } catch { q = new URLSearchParams(); }
  return {
    url, name: cleanSpaceName(q.get("jn") || ""), icon: validIconDataURI(q.get("ji") || ""),
    askName: q.get("jp") === "1", askNote: q.get("jq") === "1",
  };
}

// cleanPersonName / cleanNote: what the joiner typed on the name step. The
// space caps again on arrival and treats both as plain text.
export const PERSON_NAME_MAX = 32;
export const NOTE_MAX = 280;
export function cleanPersonName(s) {
  if (typeof s !== "string") return "";
  // eslint-disable-next-line no-control-regex
  return s.replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, "")
    .replace(/\s+/g, " ").trim().slice(0, PERSON_NAME_MAX);
}
export function cleanNote(s) {
  if (typeof s !== "string") return "";
  // eslint-disable-next-line no-control-regex
  return s.replace(/[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, "")
    .trim().slice(0, NOTE_MAX);
}

// encodeJoinProfile: {name, note} → the base64url JSON the return fragment
// carries ("#jp=<this>"). The space's decodeJoinProfile (web/static/prejoin.js)
// is the other half; test/joinprofile.test.mjs pins the two together.
export function encodeJoinProfile({ name = "", note = "" } = {}) {
  const json = JSON.stringify({ n: cleanPersonName(name), t: cleanNote(note) });
  let bin = "";
  for (const b of new TextEncoder().encode(json)) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

// cleanSpaceName: the space's name is admin-set branding, but it reaches this
// page through a URL anyone can craft — so no control characters, collapsed
// whitespace, capped length. Rendered only via textContent.
export function cleanSpaceName(s) {
  if (typeof s !== "string") return "";
  // eslint-disable-next-line no-control-regex
  const t = s.replace(/[\u0000-\u001f\u007f-\u009f​-‏‪-‮⁦-⁩]/g, "")
    .replace(/\s+/g, " ").trim();
  return t.length > NAME_MAX ? t.slice(0, NAME_MAX - 1).trimEnd() + "…" : t;
}

// validIconDataURI: a small raster data: URI or "" — never SVG (scriptable),
// never a remote URL (the page CSP pins img-src to self + data: anyway).
export function validIconDataURI(s) {
  if (typeof s !== "string" || s.length > ICON_MAX) return "";
  return /^data:image\/(png|jpeg|webp);base64,[A-Za-z0-9+/]+={0,2}$/.test(s) ? s : "";
}

// 🤖 The domains Eleven itself hosts spaces under (the fleet's sqid
// subdomains, e.g. cnz.11ch.at, and the older spaces.elevenmessenger.com).
// Every page served there is Eleven's own code, so a crafted link can't land
// someone on a page Eleven doesn't run. It CAN still point at a genuine
// Eleven space that someone created and dressed in another space's name and
// photo (jn/ji) — but a sqid line like "cnz.11ch.at" never helped a person spot
// that either, so the address adds nothing they can act on and stays off
// screen (Paul, 2026-11-05: a space goes by its name). 11relay.com is deliberately NOT here: a try-*/r-* relay fronts
// whatever server someone runs locally, so it's as unvouched as any custom
// domain.
const ELEVEN_HOSTED = ["11ch.at", "elevenmessenger.com"];

export function elevenHosted(url) {
  let u;
  try { u = new URL(url); } catch { return false; }
  if (u.protocol !== "https:" || u.port) return false;
  const h = u.hostname.toLowerCase();
  return ELEVEN_HOSTED.some((d) => h.endsWith("." + d));
}

// joinWhereLine is the anti-spoofing half of the join card, made quiet: "" when
// the destination is an Eleven-hosted space (the name heads the card, and the
// address would say nothing), else one plain line naming where the person is
// about to be sent — a custom domain or self-hosted server whose pages Eleven
// doesn't vouch for, where the address IS the thing worth checking against
// the (untrusted, link-supplied) name above it. (A custom domain is also a
// human-chosen name, e.g. chat.example.org, not a sqid — it reads fine.)
export function joinWhereLine(url) {
  if (elevenHosted(url)) return "";
  let host = "";
  try { host = new URL(url).host; } catch { return ""; }
  return host ? "This space lives at " + host + "." : "";
}

// parseClaimLink reads a demo space's "Keep this space" deep link,
// #claim=<host>[&jn=<name>], into { host, name } (host lowercased; "" when
// absent or malformed). The name is display-only and untrusted, like the join
// card's — cleaned here, shown on the claim screen, never saved.
export function parseClaimLink(hash) {
  const m = /^#claim=([A-Za-z0-9.-]+)(?:&jn=([^&]*))?$/.exec(hash || "");
  if (!m) return { host: "", name: "" };
  let name = "";
  try { name = cleanSpaceName(decodeURIComponent(m[2] || "")); } catch { name = ""; }
  return { host: m[1].toLowerCase(), name };
}

// validJoinReturn: only ever send a signed-in person to an https /join/ page
// (http allowed for localhost dev). Instance hosts are arbitrary custom
// domains, so no host allowlist is possible — the join card names the
// destination's host when it isn't Eleven-hosted (joinWhereLine), and the
// path/scheme pin means the worst a crafted link can do is land someone on a
// join page they can close.
export function validJoinReturn(url) {
  let u;
  try { u = new URL(url); } catch { return false; }
  const local = u.hostname === "localhost" || u.hostname === "127.0.0.1";
  if (u.protocol !== "https:" && !(u.protocol === "http:" && local)) return false;
  if (u.username || u.password) return false;
  // /ask is the open join link's page (docs/open-join-links.md).
  return u.pathname.startsWith("/join/") || u.pathname === "/ask";
}

// The stash shape. Parked (not held in a variable) because the anchor doors
// (Apple/Google/…) leave this page and re-enter it — a fragment or a
// variable wouldn't survive the trip.
// 🤖 It lives in localStorage (JOIN_RETURN_KEY), not tab-scoped
// sessionStorage: the email door's magic link opens a NEW tab, and a
// tab-scoped return stayed behind in the old one — the person signed in to
// an empty list and the invite was never claimed (Esther, 2026-11). Shared
// across this origin's tabs, whichever tab finishes signing in sends them
// back. It holds only the space's return URL (carrying the space's own
// nonce) and the display context — never the invite secret, which never
// leaves the space's origin.
export const JOIN_RETURN_KEY = "home_join_return";
export function stashJoinReturn(url, now, ctx = {}) {
  return JSON.stringify({
    v: 1, url: String(url), at: now,
    name: cleanSpaceName(ctx.name || ""), icon: validIconDataURI(ctx.icon || ""),
    askName: !!ctx.askName, askNote: !!ctx.askNote,
  });
}

export function readJoinReturnStash(json, now) {
  const c = readJoinContextStash(json, now);
  return c ? c.url : "";
}

// readJoinContextStash: the whole stash ({url, name, icon}) while it's live
// and its URL passes the guard, else null. Validated on BOTH ends.
export function readJoinContextStash(json, now) {
  let s = null;
  try { s = JSON.parse(json || "null"); } catch { return null; }
  if (!s || typeof s.url !== "string" || typeof s.at !== "number") return null;
  if (now < s.at || now - s.at > MAX_AGE_MS) return null;
  if (!validJoinReturn(s.url)) return null;
  return {
    url: s.url, name: cleanSpaceName(s.name || ""), icon: validIconDataURI(s.icon || ""),
    askName: s.askName === true, askNote: s.askNote === true,
  };
}

// 🤖 A lapsed return is still worth one honest line ("open your invite link
// again") — but only for a day; a week-old abandoned join resurfacing on an
// ordinary visit would be noise.
const LAPSE_NOTICE_MS = 24 * 60 * 60 * 1000;

// joinReturnStatus reads a stash into { live, lapsed }: live = the context
// while it's within its hour (readJoinContextStash); lapsed = { name } when
// a once-valid return ran past its hour within the last day, so the list can
// say so instead of silently showing it. At most one is non-null.
export function joinReturnStatus(json, now) {
  const none = { live: null, lapsed: null };
  const live = readJoinContextStash(json, now);
  if (live) return { live, lapsed: null };
  let s = null;
  try { s = JSON.parse(json || "null"); } catch { return none; }
  if (!s || typeof s.url !== "string" || typeof s.at !== "number") return none;
  if (!validJoinReturn(s.url)) return none;
  const age = now - s.at;
  if (age <= MAX_AGE_MS || age > MAX_AGE_MS + LAPSE_NOTICE_MS) return none;
  return { live: null, lapsed: { name: cleanSpaceName(s.name || "") } };
}

// takeJoinReturn CONSUMES the pending return from every store it might sit
// in (localStorage, plus the tab-scoped sessionStorage a tab opened before
// the move still holds): read, then remove from all of them, in one
// synchronous run — so the tab that takes it is the only one that acts on
// it; any other tab reads nothing afterwards and shows the plain list, never
// a loop. (Two tabs finishing sign-in in the very same instant could both
// read it before either removes it — localStorage has no compare-and-delete
// — and both head back to the same join page. The space's nonce stash is
// single-use, so the second lands in the chat, never a second claim.)
// stores: objects with getItem/removeItem; one that throws is skipped.
export function takeJoinReturn(stores, now) {
  const out = { live: null, lapsed: null };
  for (const st of stores) {
    let raw = "";
    try { raw = st.getItem(JOIN_RETURN_KEY) || ""; } catch { continue; }
    if (!raw || out.live) continue;
    const r = joinReturnStatus(raw, now);
    if (r.live) { out.live = r.live; out.lapsed = null; }
    else if (r.lapsed && !out.lapsed) out.lapsed = r.lapsed;
  }
  for (const st of stores) {
    try { st.removeItem(JOIN_RETURN_KEY); } catch { /* skipped */ }
  }
  return out;
}

// peekJoinReturn: the live context without consuming it (the join card and
// the "is a join pending?" checks).
export function peekJoinReturn(stores, now) {
  for (const st of stores) {
    let raw = "";
    try { raw = st.getItem(JOIN_RETURN_KEY) || ""; } catch { continue; }
    const c = raw ? readJoinContextStash(raw, now) : null;
    if (c) return c;
  }
  return null;
}

// lapsedJoinLine: the inline line for a join whose hour ran out. The name is
// untrusted display text — cleaned here, rendered via textContent.
export function lapsedJoinLine(name) {
  const n = cleanSpaceName(name || "");
  return n
    ? "Joining " + n + " timed out. Open your invite link again to finish."
    : "Joining that space timed out. Open your invite link again to finish.";
}

// 🤖 joinSwitched: the tab painted "Join <A>", but the return it's about to
// take now points somewhere else — another tab opened a second invite and
// overwrote the shared stash. Never follow that silently: the person thinks
// they're joining A. True only when both are known and differ.
export function joinSwitched(paintedURL, takenURL) {
  return !!paintedURL && !!takenURL && paintedURL !== takenURL;
}

// 🤖 The magic-link binding. The email door's link opens a NEW tab, and only
// that tab may take the join (joinSeenHere) — but only for the address the
// join tab actually asked a code for. Without the binding, any #email= boot
// within the hour (someone else's link, an old mail) would carry a pending
// join it had nothing to do with. Short-lived: a code works for 15 minutes.
export const JOIN_EMAIL_KEY = "home_join_email";
const JOIN_EMAIL_MAX_AGE_MS = 20 * 60 * 1000;

export function stashJoinEmail(email, now) {
  return JSON.stringify({ v: 1, email: String(email || "").trim().toLowerCase(), at: now });
}

// joinEmailMatches: the marker is fresh and names this link's address
// (case-insensitive — the server's whole normalisation is lowercase).
export function joinEmailMatches(json, email, now) {
  let s = null;
  try { s = JSON.parse(json || "null"); } catch { return false; }
  if (!s || typeof s.email !== "string" || typeof s.at !== "number" || !s.email) return false;
  if (now < s.at || now - s.at > JOIN_EMAIL_MAX_AGE_MS) return false;
  return s.email === String(email || "").trim().toLowerCase();
}

// emailFromLinkHash: the address in a "#email=<addr>&code=<6 digits>" boot
// fragment (the same shape home.js's magic-link boot accepts), or "".
export function emailFromLinkHash(hash) {
  const m = /^#email=([^&]*)&code=\d{6}$/.exec(hash || "");
  if (!m) return "";
  try { return decodeURIComponent(m[1]); } catch { return ""; }
}

// withReturnMarks stamps the trip back: anon=1 ("Continue without signing
// in"), or key=1 (this tab holds the key that opens the person's list, so the
// space's silent save will work) and home=<this origin> (so the space
// remembers where this person signs in). The su= nonce already on the URL is
// what makes the space believe any of it.
// 🤖 app=1 — "Use the Eleven app instead": no sign-in here; the space page
// hands the invite to the app (copy it, then get or open the app). Like
// anon, it carries nothing else.
// 🤖 profile ({name, note}, from the name step) rides the FRAGMENT: it's the
// joiner's own words, and a query string would land in the space's logs.
export function withReturnMarks(url, { anon = false, key = false, home = "", app = false, profile = null } = {}) {
  let u;
  try { u = new URL(url); } catch { return url; }
  if (app) {
    u.searchParams.set("app", "1");
  } else if (anon) {
    u.searchParams.set("anon", "1");
  } else {
    if (key) u.searchParams.set("key", "1");
    if (home) u.searchParams.set("home", home);
  }
  if (profile && cleanPersonName(profile.name)) u.hash = "jp=" + encodeJoinProfile(profile);
  return u.toString();
}

// validAltHome: what a person typed into "Sign in somewhere else" — a host
// ("home.example.org") or a full address — as a bare https origin, or "".
// Plain http only for local dev hosts; no credentials, no path, no query.
export function validAltHome(input) {
  let s = typeof input === "string" ? input.trim() : "";
  if (!s) return "";
  if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(s)) s = "https://" + s;
  let u;
  try { u = new URL(s); } catch { return ""; }
  const local = u.hostname === "localhost" || u.hostname === "127.0.0.1";
  if (u.protocol !== "https:" && !(u.protocol === "http:" && local)) return "";
  if (u.username || u.password || u.search || u.hash) return "";
  if (u.pathname !== "/" && u.pathname !== "") return "";
  if (!u.hostname.includes(".") && !local) return "";
  return u.origin;
}

// forwardJoinURL hands the same return (and its display context) to another
// home server's sign-in page. The invite secret isn't in any of it — it
// stayed on the space's own origin.
export function forwardJoinURL(altOrigin, ctx) {
  let out = altOrigin.replace(/\/$/, "") + "/#joinret=" + encodeURIComponent(ctx.url);
  if (ctx.name) out += "&jn=" + encodeURIComponent(ctx.name);
  if (ctx.icon) out += "&ji=" + encodeURIComponent(ctx.icon);
  // The name step travels too: the other home asks it, and answers the space.
  if (ctx.askName) out += "&jp=1";
  if (ctx.askName && ctx.askNote) out += "&jq=1";
  return out;
}
