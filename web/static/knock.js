// Open join links — the joiner's "ask to join" (docs/open-join-links.md).
// Pure helpers for the knock flow in join.js and the Admin app's links list:
// the fragment codec, the waiting page's poll cadence and stash, and the copy
// for closed links and join counts. Framework-free so they're unit-testable
// in Node (test/knock.test.mjs).

// An open link is /ask#l=<L> or /ask#l=<L>~<b>. L is a lookup handle the
// server minted (base64url, so never "~"); b is the branding key on a sealed
// space, the same one single-use invites carry (invite.js). The fragment
// keeps both out of referrers and server logs.
export const JOIN_LINK_PREFIX = "l=";
const BRANDING_KEY_RE = /^[a-z2-7]{8,32}$/;
const LINK_ID_RE = /^[A-Za-z0-9_-]{16,128}$/;

// parseJoinLinkFragment("l=<L>~<b>") -> { L, b }, or null when the fragment
// isn't an open link (so join.js falls through to the single-use invite path).
export function parseJoinLinkFragment(frag) {
  const f = frag || "";
  if (!f.startsWith(JOIN_LINK_PREFIX)) return null;
  const [L, b = ""] = f.slice(JOIN_LINK_PREFIX.length).split("~");
  if (!LINK_ID_RE.test(L)) return null;
  return { L, b: BRANDING_KEY_RE.test(b) ? b : "" };
}

export function buildJoinLinkFragment(L, b = "") {
  return JOIN_LINK_PREFIX + L + (b ? "~" + b : "");
}

// The full shareable URL for a link on this origin.
export function joinLinkURL(origin, L, b = "") {
  return `${origin}/ask#${buildJoinLinkFragment(L, b)}`;
}

// What the joiner reads when a link can't take a request. The reasons are
// the server's (JoinLink.closedReason); anything unknown reads as "closed".
export function joinLinkClosedMessage(reason) {
  switch (reason) {
    case "expired":
      return "This link has expired. Ask whoever shared it for a new one.";
    case "full":
      return "This link has reached its limit. Ask whoever shared it for a new one.";
    default:
      return "This link isn't taking requests right now. Ask whoever shared it for a new one.";
  }
}

// How long the waiting page sleeps between status checks: brisk while the
// joiner is likely still watching, then easing off so a tab left open
// overnight costs the server one request a minute.
export function knockPollDelay(elapsedMs) {
  if (elapsedMs < 2 * 60 * 1000) return 4000;
  if (elapsedMs < 30 * 60 * 1000) return 15000;
  return 60000;
}

// The pending request, parked in this origin's localStorage so closing the
// tab (or coming back to the link tomorrow) resumes the wait instead of
// knocking again with a new keypair. The private key lives here only until
// approval moves it into the session, like lchat_session itself.
export const KNOCK_STASH_KEY = "lchat_knock";
// Matches the server's pending lifetime (joinPendingKeep): past it the
// request is gone, so the stash is too.
export const KNOCK_STASH_TTL = 30 * 24 * 60 * 60 * 1000;

export function knockStash({ link, token, pub, priv, pqPriv, name, now }) {
  return JSON.stringify({ link, token, pub, priv, pqPriv, name: name || "", at: now });
}

// readKnockStash returns the stash for link L, or null when there isn't one,
// it's for another link, it's malformed, or it has outlived the request.
export function readKnockStash(json, L, now) {
  let s;
  try {
    s = JSON.parse(json || "null");
  } catch {
    return null;
  }
  if (!s || typeof s !== "object" || s.link !== L) return null;
  if (!s.token || !s.pub || !s.priv || typeof s.at !== "number") return null;
  if (now - s.at > KNOCK_STASH_TTL) return null;
  return s;
}

// "3 of 50 joins used" when capped, else "No one has joined yet" / "1 join" /
// "1,204 joins" — pluralised and localised (AGENTS.md § Conventions).
export function joinsLabel(joins, maxJoins, locale) {
  const n = Number(joins) || 0;
  const fmt = (x) => x.toLocaleString(locale);
  if (maxJoins) return `${fmt(n)} of ${fmt(maxJoins)} ${maxJoins === 1 ? "join" : "joins"} used`;
  if (n === 0) return "No one has joined yet";
  return `${fmt(n)} ${n === 1 ? "join" : "joins"}`;
}

// 🤖 The groups an "anyone with the link" joiner lands in, as prose:
// "#general", "#general and #races", "#a, #b and #c".
export function groupListText(names) {
  const tags = (names || []).filter(Boolean).map((n) => (n.startsWith("#") ? n : `#${n}`));
  if (tags.length <= 1) return tags.join("");
  return `${tags.slice(0, -1).join(", ")} and ${tags[tags.length - 1]}`;
}

// The open-mode warning, in the space's own terms (the signed-off mock).
export function openLinkWarning(groupNames) {
  const groups = groupListText(groupNames);
  const reach = groups
    ? `They'll be able to read ${groups}, including what was said before they arrived.`
    : "They won't be in any group until someone adds them.";
  return `Anyone who finds this link can join. ${reach} You can remove anyone, and pause or delete the link at any time.`;
}

// One recent arrival through a link, for the Admin app's stream.
export function linkJoinLine(name, label) {
  return `${name || "Someone new"} joined from the ${label || "join"} link.`;
}

// The seats-full notice, pluralised and localised.
export function seatsFullNotice(paid, locale) {
  const n = Number(paid) || 0;
  return `All ${n.toLocaleString(locale)} paid ${n === 1 ? "seat is" : "seats are"} taken. People using an "anyone with the link" link now wait here for you to let them in.`;
}
