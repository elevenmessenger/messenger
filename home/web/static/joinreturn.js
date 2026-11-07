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
  return { url, name: cleanSpaceName(q.get("jn") || ""), icon: validIconDataURI(q.get("ji") || "") };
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
  return u.pathname.startsWith("/join/");
}

// The sessionStorage shape. Parked (not held in a variable) because the anchor
// doors (Apple/Google/…) leave this page and re-enter it — a fragment or a
// variable wouldn't survive the trip; tab-scoped sessionStorage does.
export function stashJoinReturn(url, now, ctx = {}) {
  return JSON.stringify({
    v: 1, url: String(url), at: now,
    name: cleanSpaceName(ctx.name || ""), icon: validIconDataURI(ctx.icon || ""),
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
  return { url: s.url, name: cleanSpaceName(s.name || ""), icon: validIconDataURI(s.icon || "") };
}

// withReturnMarks stamps the trip back: anon=1 ("Continue without signing
// in"), or key=1 (this tab holds the key that opens the person's list, so the
// space's silent save will work) and home=<this origin> (so the space
// remembers where this person signs in). 🤖 sole=1 rides beside key=1 when
// this browser is the ONLY thing that opens their spaces and there's no
// phrase yet — the welcome's phrase nudge waits on it (web/static/
// phrasenudge.js). The su= nonce already on the URL is what makes the space
// believe any of it.
export function withReturnMarks(url, { anon = false, key = false, home = "", sole = false } = {}) {
  let u;
  try { u = new URL(url); } catch { return url; }
  if (anon) {
    u.searchParams.set("anon", "1");
  } else {
    if (key) u.searchParams.set("key", "1");
    if (key && sole) u.searchParams.set("sole", "1");
    if (home) u.searchParams.set("home", home);
  }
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
  return out;
}
