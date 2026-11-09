// Pure decision helpers for the sign-in-first join page (docs/superpowers/specs/
// 2026-07-31-signup-first-join-design.md, and docs/onboarding-and-home-server.md
// § Sign-in-first invites): which links go straight to the home sign-in page,
// and how the round trip to the home server is stamped so a forged or stale
// ?su= marker never reads as "signed up". No DOM, no storage — join.js owns
// those — so this is Node-testable (test/prejoin.test.mjs).

// Relative specifier so this resolves both in the browser (/static/) and in
// the Node tests.
import { validHomeOrigin } from "./homeorigin.js";

export const PREJOIN_STASH_KEY = "lchat_prejoin";

// A pre-join round trip should be minutes; an hour-old stash is an abandoned
// one — reading it as a fresh sign-up would put a stale "saved" promise on the
// welcome card.
const MAX_AGE_MS = 60 * 60 * 1000;

// offerPrejoin: the sign-in-first redirect happens only for a FRESH person
// (join/setup kinds — device links and adopts already have an identity), only
// where a home server exists to sign into, and never in the native
// embed/wrapper (the apps own their sign-in). signedUp means the round trip
// already happened.
//
// fromHome (the setup link's ?src=home) is the other established identity:
// this person just created the space FROM their signed-in Eleven page, which
// already saved it to their account — asking them to sign in again, one tap
// after signing in, is the flow contradicting itself. They meet the sign-in
// once more at the end, where it belongs: the setup conversation's keys-home
// step, adding this space's key to the account they already have.
// 🤖 "knock" is an open join link's request (docs/open-join-links.md): the
// same door, then home's name step with a note for the admins.
export function offerPrejoin({ kind, homeOrigin, embed, native, signedUp, fromHome }) {
  if (embed || native || signedUp || fromHome) return false;
  if (kind !== "join" && kind !== "setup" && kind !== "knock") return false;
  return typeof homeOrigin === "string" && homeOrigin.startsWith("http");
}

// 🤖 JOIN_RETURN_VERSION / homeSupportsSigninFirst: the space hands a fresh
// joiner to home with NO card of its own, so it first asks home (GET
// /api/features, cross-origin) whether it speaks this contract — the "Join
// <space>" card with its "…" menu (anon=1) and key step (key=1, home=). An
// older home, or one that can't be reached in time, would strand them: no
// way back to the space and no way to join without an account. Anything but
// a clear yes → the classic welcome card.
export const JOIN_RETURN_VERSION = 2;
// 🤖 Contract v3: home also runs the shared "How should <space> see you?"
// step when asked (&jp=1 / &jq=1) and returns its answer in the fragment
// (readReturnProfile). A v2 home still gets the joiner here — Eleven asks
// their name in the chat instead.
export const JOIN_PROFILE_VERSION = 3;
export function homeSupportsJoinProfile(features) {
  return !!features && typeof features === "object" &&
    typeof features.join_return === "number" && features.join_return >= JOIN_PROFILE_VERSION;
}
export function homeSupportsSigninFirst(features) {
  return !!features && typeof features === "object" &&
    typeof features.join_return === "number" && features.join_return >= JOIN_RETURN_VERSION;
}

// 🤖 claimOnReturn: back from the home round trip (signed in, or having
// chosen "Continue without signing in" there), a fresh join/setup claims at
// once — the person already made their choice on the home card, so the
// classic welcome card (Open in the app / Continue in the browser) would
// only ask it again. Other kinds keep their own card.
export function claimOnReturn({ kind, returned }) {
  return !!returned && (kind === "join" || kind === "setup");
}

// autoEnrolOnClaim: whether a just-claimed session should be pushed into the
// person's Eleven account immediately, with no tap (launchEnrol's `auto`).
// True for the two arrivals that already signed in on the way here — the
// signup-first joiner, and the creator following ?src=home out of their own
// Eleven page — because in both the home-tab session is minutes old and can
// complete the save silently. Everyone else keeps the ordinary path, where
// Eleven asks at the end of the conversation.
//
// 🤖 The signup-first joiner additionally needs keyReady (home's &key=1):
// an Apple/Google/email sign-in proves who you are but can't open the
// encrypted list, so unless home finished the key step the silent save
// would fail and show /enroll's full card mid-join. Without it the claim
// goes straight to the chat, and Eleven's access step offers the save later.
//
// Never in the native embed (the apps own their sign-in), and never without a
// home server to save into (self-hosters).
export function autoEnrolOnClaim({ signedUp, keyReady, fromHome, homeOrigin, embed }) {
  if (embed) return false;
  if (!(typeof homeOrigin === "string" && homeOrigin.startsWith("http"))) return false;
  return !!((signedUp && keyReady) || fromHome);
}

// prejoinStash packages what must survive the navigation away: the invite
// fragment (the secret NEVER travels to the home origin — it waits here, on
// the instance origin) and the nonce the return marker must echo.
export function prejoinStash({ frag, nonce, now }) {
  return JSON.stringify({ v: 1, frag: String(frag || ""), nonce: String(nonce || ""), at: now });
}

// readPrejoinReturn: ?su=<nonce> marks a return from the home sign-in. It
// counts only when the nonce matches a fresh stash — anyone can type ?su=1,
// but only this browser holds the stash minted before leaving.
//
// 🤖 The marks home adds beside it, all trusted only behind that nonce:
//   anon=1        — "Continue without signing in" (claim, no account);
//   key=1         — home holds the key that opens their list, so the
//                   silent save will work;
//   home=<origin> — which home they signed in at ("Sign in somewhere
//                   else"), validated to a bare https origin;
//   app=1         — "Use the Eleven app instead": no sign-in, hand the
//                   invite to the native app.
//
// 🤖 lost says why a ?su= return found no invite to finish, so the page can
// say something a person can act on instead of "missing its secret":
//   "expired" — this browser's stash matched but ran past its hour;
//   "missing" — no matching stash here at all (another browser opened the
//               return, storage was cleared, or another tab already used it).
// "" whenever there's no ?su= or the return is genuine.
export function readPrejoinReturn({ search, storedJSON, now }) {
  const none = { returned: false, signedUp: false, anon: false, app: false, keyReady: false, home: "", frag: "", lost: "" };
  const q = new URLSearchParams(search || "");
  const su = q.get("su") || "";
  if (!su) return none;
  const missing = { ...none, lost: "missing" };
  let stash = null;
  try { stash = JSON.parse(storedJSON || "null"); } catch { return missing; }
  if (!stash || typeof stash.nonce !== "string" || stash.nonce !== su) return missing;
  if (typeof stash.at !== "number" || now < stash.at) return missing;
  if (now - stash.at > MAX_AGE_MS) return { ...none, lost: "expired" };
  const anon = q.get("anon") === "1";
  // 🤖 app=1: "Use the Eleven app instead" — no sign-in happened here; the
  // page hands the invite to the app (join.js showAppHandoff).
  const app = !anon && q.get("app") === "1";
  return {
    returned: true,
    signedUp: !anon && !app,
    anon,
    app,
    keyReady: !anon && !app && q.get("key") === "1",
    home: anon || app ? "" : validHomeOrigin(q.get("home") || ""),
    frag: String(stash.frag || ""),
    lost: "",
  };
}

// 🤖 prejoinLostMessage: the join page's line for a return that can't
// finish (readPrejoinReturn's lost). Both point at the one fix that works —
// the invite link itself, whose secret is still good unless someone used it.
export function prejoinLostMessage(lost) {
  if (lost === "expired") return "This sign-in took too long. Open your invite link again to join.";
  return "This browser doesn’t have your invite any more. Open your invite link again to join.";
}

// 🤖 The display-only invite context handed to the home card ("Join <name>"),
// capped so a long name can't balloon the URL. Home re-validates and caps
// both — it treats them as untrusted. The icon is a small data: URI or
// nothing. Never the invite secret, never the space description.
const NAME_MAX = 80;
const ICON_MAX = 24000;
export function joinContextParams({ name, icon, askName, askNote } = {}) {
  let out = "";
  if (askName) out += "&jp=1";
  if (askName && askNote) out += "&jq=1";
  const n = typeof name === "string" ? name.trim().slice(0, NAME_MAX) : "";
  if (n) out += "&jn=" + encodeURIComponent(n);
  if (typeof icon === "string" && icon.length <= ICON_MAX && /^data:image\/(png|jpeg|webp);base64,/.test(icon)) {
    out += "&ji=" + encodeURIComponent(icon);
  }
  return out;
}

// homeSigninURL builds the door: the home page reads #joinret=<url> (a
// fragment, so the return URL never appears in home's server logs) and sends
// the person back to it once signed in. Only the nonce rides the return URL;
// the display context (joinContextParams) rides beside it.
export function homeSigninURL(homeOrigin, origin, pathname, nonce, ctx) {
  const ret = origin + pathname + "?su=" + encodeURIComponent(nonce);
  return homeOrigin.replace(/\/$/, "") + "/#joinret=" + encodeURIComponent(ret) + joinContextParams(ctx);
}

// 🤖 readReturnProfile: the name step's answer, from the return URL's
// "#jp=<base64url JSON {n, t}>" (home's encodeJoinProfile — the pair is
// pinned by test/joinprofile.test.mjs). Trust it only behind a matched
// nonce (readPrejoinReturn); it's the joiner's own words, capped and cleaned
// again here. Returns { name, note }, or null when there's none.
const PERSON_NAME_MAX = 32;
const NOTE_MAX = 280;
export function readReturnProfile(hash) {
  const m = /^#jp=([A-Za-z0-9_-]+)$/.exec(hash || "");
  if (!m) return null;
  let obj;
  try {
    const b64 = m[1].replace(/-/g, "+").replace(/_/g, "/");
    const bin = atob(b64 + "=".repeat((4 - (b64.length % 4)) % 4));
    obj = JSON.parse(new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0))));
  } catch {
    return null;
  }
  // eslint-disable-next-line no-control-regex
  const strip = (v, keepNewline) => (typeof v === "string" ? v : "").replace(keepNewline
    ? /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g
    : /[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, "");
  const name = strip(obj && obj.n, false).replace(/\s+/g, " ").trim().slice(0, PERSON_NAME_MAX);
  if (!name) return null;
  return { name, note: strip(obj.t, true).trim().slice(0, NOTE_MAX) };
}
