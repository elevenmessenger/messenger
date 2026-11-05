// Invite-link fragment codec (see docs/onboarding-and-home-server.md).
// New links carry a versioned fingerprint — /join/join#e1.<T> or #e1.<T>~<name> —
// so clients (web paste-to-join, the iOS and Mac apps) can recognise an Eleven
// invite deterministically and offline, and future format changes can bump the
// version. Old unprefixed #<T> links parse identically. Pure and framework-free
// so it's unit-testable in Node (test/invite.test.mjs).

export const INVITE_PREFIX = "e1.";

// The branding key's shape (docs/no-plaintext.md): lowercase base32, minted
// 10 chars, tolerated 8–32 so the length can be dialed without a format bump.
// Used to disambiguate the third fragment slot from legacy names containing a
// raw "~" (encodeURIComponent leaves "~" unescaped; new builders escape it).
const BRANDING_KEY_RE = /^[a-z2-7]{8,32}$/;

// parseInviteFragment("e1.<T>~<name>~<b>") -> { T, name, b }, name URL-decoded
// ("" if absent or undecodable), b the branding key when the link carries one
// (sealed instances put it in every minted link). Accepts unprefixed legacy
// fragments and the older 1- and 2-slot forms; slot order is fixed (T first)
// so old parsers keep claiming from new links.
export function parseInviteFragment(frag) {
  let f = frag || "";
  if (f.startsWith(INVITE_PREFIX)) f = f.slice(INVITE_PREFIX.length);
  const parts = f.split("~");
  const T = parts[0];
  let name = parts.slice(1).join("~");
  let b = "";
  const last = parts[parts.length - 1];
  if (parts.length >= 3 && BRANDING_KEY_RE.test(last)) {
    b = last;
    name = parts.slice(1, -1).join("~");
  }
  return { T, name: safeDecode(name), b };
}

// buildInviteFragment(T, name?, b?) -> "e1.<T>", "e1.<T>~<encoded name>", or
// "e1.<T>~<encoded name>~<b>" (name slot kept, possibly empty, whenever b is
// present). All minters use this, so every new link carries the fingerprint —
// and, on a sealed instance, the branding key.
export function buildInviteFragment(T, name = "", b = "") {
  let f = INVITE_PREFIX + T;
  if (name || b) f += "~" + encodeURIComponent(name).replace(/~/g, "%7E");
  if (b) f += "~" + b;
  return f;
}

// True when the fragment carries the versioned fingerprint — the deterministic
// "this is an Eleven invite" signal (an arbitrary URL with /join/ in it isn't).
export function hasInviteFingerprint(frag) {
  return (frag || "").startsWith(INVITE_PREFIX);
}

function safeDecode(s) {
  try {
    return decodeURIComponent(s);
  } catch {
    return "";
  }
}

// ---- 🤖 short invite links (docs/short-links.md) ----------------------------
// A space at <label>.11ch.at shares its invites as https://11ch.at/<label>#e1.<T>
// — the links redirector on the apex sends the browser to
// https://<label>.11ch.at/join/join, and the browser carries the #fragment
// (the secret) across the redirect without sending it to anyone. The fragment
// grammar is unchanged (still "e1."), so join.js reads either shape the same.
//
// The apex list is compiled in — never taken from the server — so a
// compromised instance can't steer the short form (and the secret riding it)
// to a domain it controls. Pinned with the Go and Swift twins by
// test/invite-links.vectors.json.

export const SHORT_LINK_APEXES = ["11ch.at", "dev.11ch.at"];
const SHORT_LINK_LABEL_RE = /^[0-9a-z]{3,32}$/;

// shortInviteBase("https://cnz.11ch.at") -> "https://11ch.at/cnz"; "" when the
// origin has no short form (custom domains, hyphenated canaries, ports, http).
export function shortInviteBase(origin) {
  const m = /^https:\/\/([^/:@]+)$/.exec(String(origin || ""));
  if (!m) return "";
  const host = m[1].toLowerCase();
  for (const apex of SHORT_LINK_APEXES) {
    if (!host.endsWith("." + apex)) continue;
    const label = host.slice(0, -apex.length - 1);
    if (SHORT_LINK_LABEL_RE.test(label)) return `https://${apex}/${label}`;
  }
  return "";
}

// buildInviteLink: the one place a shareable invite URL is assembled.
//   origin       this space's origin (location.origin)
//   shortLinks   the server says the apex serves short links (/api/group
//                short_links) — a yes/no; the short form itself is derived
//                from origin + the compiled apex list
//   hintsSealed  the name + branding key also ride the invite's sealed
//                payload (DM invites), so a short link can drop them from the
//                fragment. Long links always keep them: an older app reading
//                a long link only knows to look in the fragment.
export function buildInviteLink({ origin, shortLinks = false, T, name = "", b = "", hintsSealed = false }) {
  const base = shortLinks ? shortInviteBase(origin) : "";
  if (base) return `${base}#${hintsSealed ? buildInviteFragment(T) : buildInviteFragment(T, name, b)}`;
  return `${origin}/join/join#${buildInviteFragment(T, name, b)}`;
}

// parseInviteLink(text) -> { origin, joinURL, fragment, short } | null.
// Accepts a long link (any http(s) origin, a /join/ path, a non-empty
// secret) or a short one (https on a known apex, exactly one label-shaped
// path segment, an "e1." fragment), and expands a short link to the join
// page it redirects to — so every caller sees one shape and nothing needs
// the redirector to work out where an invite leads.
export function parseInviteLink(text) {
  let u;
  try {
    u = new URL(String(text || "").trim());
  } catch {
    return null;
  }
  if (u.protocol !== "https:" && u.protocol !== "http:") return null;
  if (u.username || u.password) return null;
  const fragment = u.hash.slice(1);
  if (!parseInviteFragment(fragment).T) return null;
  if (u.pathname.includes("/join/")) {
    return { origin: u.origin, joinURL: u.href, fragment, short: false };
  }
  const label = u.pathname.slice(1);
  // URL() folds a default ":443" away, so look for any explicit port in the
  // raw authority — the Go and Swift twins refuse ports, and so must this.
  const explicitPort = /^[a-z]+:\/\/[^/?#]*:\d*(?=[/?#]|$)/i.test(String(text).trim());
  if (
    u.protocol === "https:" &&
    !u.port &&
    !explicitPort &&
    SHORT_LINK_APEXES.includes(u.hostname) &&
    SHORT_LINK_LABEL_RE.test(label) &&
    hasInviteFingerprint(fragment)
  ) {
    const origin = `https://${label}.${u.hostname}`;
    return { origin, joinURL: `${origin}/join/join#${fragment}`, fragment, short: true };
  }
  return null;
}
