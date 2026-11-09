// Tests for the signup-first join page's pure decision helpers (prejoin.js).
import test from "node:test";
import assert from "node:assert/strict";
import {
  PREJOIN_STASH_KEY, offerPrejoin, prejoinStash, readPrejoinReturn, homeSigninURL,
  autoEnrolOnClaim, claimOnReturn, joinContextParams, homeSupportsSigninFirst, JOIN_RETURN_VERSION, prejoinLostMessage,
} from "../web/static/prejoin.js";

const HOME = "https://home.example.com";
const base = { kind: "join", homeOrigin: HOME, embed: false, native: false, signedUp: false };

test("offerPrejoin: fresh join/setup kinds with a home server", () => {
  assert.equal(offerPrejoin(base), true);
  assert.equal(offerPrejoin({ ...base, kind: "setup" }), true);
  // 🤖 An open join link's request goes through the same door.
  assert.equal(offerPrejoin({ ...base, kind: "knock" }), true);
});

test("offerPrejoin: never for established or unsupported contexts", () => {
  for (const kind of ["device", "adopt", "adopt-admin"]) {
    assert.equal(offerPrejoin({ ...base, kind }), false);
  }
  assert.equal(offerPrejoin({ ...base, homeOrigin: "" }), false);
  assert.equal(offerPrejoin({ ...base, homeOrigin: "__HOME_ORIGIN__" }), false);
  assert.equal(offerPrejoin({ ...base, embed: true }), false);
  assert.equal(offerPrejoin({ ...base, native: true }), false);
  assert.equal(offerPrejoin({ ...base, signedUp: true }), false);
});

// The create-a-space journey: home hands over /join/setup?src=home moments
// after a sign-in there (and having already saved the space to that account).
// Leading with the sign-in door again reads as the flow forgetting.
test("offerPrejoin: a setup link from a signed-in home page never leads with sign-in", () => {
  assert.equal(offerPrejoin({ ...base, kind: "setup", fromHome: true }), false);
  assert.equal(offerPrejoin({ ...base, kind: "join", fromHome: true }), false);
  assert.equal(offerPrejoin({ ...base, kind: "setup", fromHome: false }), true);
});

// One sign-in per space: an arrival that already signed in on the way here
// enrols itself at claim time, so nothing asks again later.
test("autoEnrolOnClaim: the two already-signed-in arrivals, and nobody else", () => {
  const at = { homeOrigin: HOME, embed: false };
  assert.equal(autoEnrolOnClaim({ ...at, signedUp: true, keyReady: true }), true);
  // 🤖 Signed in through a door that can't open the list (Apple/email with
  // the key step skipped): no silent save — it would only fail into
  // /enroll's full card. Eleven's access step asks later instead.
  assert.equal(autoEnrolOnClaim({ ...at, signedUp: true, keyReady: false }), false);
  assert.equal(autoEnrolOnClaim({ ...at, fromHome: true }), true);
  assert.equal(autoEnrolOnClaim({ ...at }), false, "a cold joiner still meets the ask");
  assert.equal(autoEnrolOnClaim({ ...at, fromHome: true, embed: true }), false);
  assert.equal(autoEnrolOnClaim({ signedUp: true, fromHome: true, homeOrigin: "", embed: false }), false);
  assert.equal(autoEnrolOnClaim({ signedUp: true, keyReady: true, homeOrigin: "__HOME_ORIGIN__", embed: false }), false);
});

// 🤖 Back from home, a fresh join/setup claims without the classic card —
// the choice (sign in, or not) was already made on the home card.
test("claimOnReturn: only a genuine return, only fresh kinds", () => {
  assert.equal(claimOnReturn({ kind: "join", returned: true }), true);
  assert.equal(claimOnReturn({ kind: "setup", returned: true }), true);
  assert.equal(claimOnReturn({ kind: "join", returned: false }), false);
  for (const kind of ["device", "adopt", "adopt-admin"]) {
    assert.equal(claimOnReturn({ kind, returned: true }), false);
  }
});

test("round trip: stash then read back on a genuine return", () => {
  const now = 1_000_000;
  const stored = prejoinStash({ frag: "e1.SECRET~Ann~bkey", nonce: "n0nce", now });
  const r = readPrejoinReturn({ search: "?su=n0nce", storedJSON: stored, now: now + 5000 });
  assert.deepEqual(r, {
    returned: true, signedUp: true, anon: false, app: false, keyReady: false, home: "", frag: "e1.SECRET~Ann~bkey", lost: "",
  });
});

// 🤖 The marks home adds beside the nonce: key readiness, which home they
// signed in at, and the "Continue without signing in" choice.
test("readPrejoinReturn: key, home and anon marks", () => {
  const now = 1_000_000;
  const stored = prejoinStash({ frag: "f", nonce: "n", now });
  const at = (search) => readPrejoinReturn({ search, storedJSON: stored, now });
  const signed = at("?su=n&key=1&home=" + encodeURIComponent("https://alt.example.org"));
  assert.equal(signed.signedUp, true);
  assert.equal(signed.keyReady, true);
  assert.equal(signed.home, "https://alt.example.org");
  // A home mark that isn't a bare https origin is dropped, never followed.
  assert.equal(at("?su=n&home=" + encodeURIComponent("http://alt.example.org")).home, "");
  assert.equal(at("?su=n&home=" + encodeURIComponent("https://alt.example.org/evil?x=1")).home, "");
  assert.equal(at("?su=n&home=javascript:alert(1)").home, "");
  // Anonymous: returned (claim), but not signed up, no key, no home.
  const anon = at("?su=n&anon=1&key=1&home=" + encodeURIComponent("https://alt.example.org"));
  assert.deepEqual(anon, { returned: true, signedUp: false, anon: true, app: false, keyReady: false, home: "", frag: "f", lost: "" });
  // 🤖 The app handoff: returned (the invite is recovered), nothing else.
  const app = at("?su=n&app=1&key=1&home=" + encodeURIComponent("https://alt.example.org"));
  assert.deepEqual(app, { returned: true, signedUp: false, anon: false, app: true, keyReady: false, home: "", frag: "f", lost: "" });
  // Marks without the nonce count for nothing.
  assert.equal(readPrejoinReturn({ search: "?anon=1&key=1", storedJSON: stored, now }).returned, false);
  assert.equal(readPrejoinReturn({ search: "?su=forged&key=1", storedJSON: stored, now }).keyReady, false);
});

const NONE = { returned: false, signedUp: false, anon: false, app: false, keyReady: false, home: "", frag: "", lost: "" };
// 🤖 A ?su= return that can't finish still says WHY (lost), so the page can
// tell the person to open the invite again instead of blaming the link.
const MISSING = { ...NONE, lost: "missing" };
const EXPIRED = { ...NONE, lost: "expired" };
test("readPrejoinReturn: no marker, forged nonce, stale stash, clock skew", () => {
  const now = 1_000_000;
  const stored = prejoinStash({ frag: "f", nonce: "good", now });
  assert.deepEqual(readPrejoinReturn({ search: "", storedJSON: stored, now }),
    NONE, "no ?su= — nothing was lost");
  assert.deepEqual(readPrejoinReturn({ search: "?su=evil", storedJSON: stored, now }),
    MISSING);
  assert.deepEqual(readPrejoinReturn({ search: "?su=good", storedJSON: stored, now: now + 61 * 60 * 1000 }),
    EXPIRED);
  assert.deepEqual(readPrejoinReturn({ search: "?su=good", storedJSON: stored, now: now - 1000 }),
    MISSING);
  assert.deepEqual(readPrejoinReturn({ search: "?su=good", storedJSON: "not json", now }),
    MISSING);
  assert.deepEqual(readPrejoinReturn({ search: "?su=good", storedJSON: "", now }),
    MISSING);
  // A lost return never carries the secret or any trusted mark.
  const late = readPrejoinReturn({ search: "?su=good&key=1&home=https%3A%2F%2Fh.example.org", storedJSON: stored, now: now + 2 * 60 * 60 * 1000 });
  assert.equal(late.frag, "");
  assert.equal(late.keyReady, false);
  assert.equal(late.home, "");
});

test("prejoinLostMessage: friendly, actionable, never 'missing its secret'", () => {
  assert.equal(prejoinLostMessage("expired"), "This sign-in took too long. Open your invite link again to join.");
  assert.match(prejoinLostMessage("missing"), /Open your invite link again to join/);
  for (const why of ["expired", "missing"]) assert.doesNotMatch(prejoinLostMessage(why), /secret/);
});

test("homeSigninURL: return URL rides the fragment, encoded, no invite secret", () => {
  const url = homeSigninURL(HOME, "https://chat.example.com", "/join/abc", "n+once");
  assert.equal(url,
    HOME + "/#joinret=" + encodeURIComponent("https://chat.example.com/join/abc?su=" + encodeURIComponent("n+once")));
  assert.equal(homeSigninURL(HOME + "/", "https://c.example.com", "/join/x", "n"),
    HOME + "/#joinret=" + encodeURIComponent("https://c.example.com/join/x?su=n"));
});

// 🤖 The display-only invite context: capped name, data:image icons only.
test("homeSigninURL: carries the space name and a small photo, display-only", () => {
  const url = homeSigninURL(HOME, "https://c.example.com", "/join/x", "n", { name: "Book club & co", icon: "data:image/jpeg;base64,AAAA" });
  assert.equal(url, HOME + "/#joinret=" + encodeURIComponent("https://c.example.com/join/x?su=n") +
    "&jn=" + encodeURIComponent("Book club & co") + "&ji=" + encodeURIComponent("data:image/jpeg;base64,AAAA"));
  assert.equal(joinContextParams({ name: "   " }), "");
  assert.equal(joinContextParams({ name: "x".repeat(200) }), "&jn=" + "x".repeat(80));
  assert.equal(joinContextParams({ icon: "https://evil.example.com/p.png" }), "");
  assert.equal(joinContextParams({ icon: "data:image/svg+xml;base64,AAAA" }), "", "no SVG — scriptable");
  assert.equal(joinContextParams({ icon: "data:image/png;base64," + "A".repeat(30000) }), "", "oversized dropped");
  assert.equal(joinContextParams(), "");
});

// 🤖 No card on the space means home MUST speak the contract — anything but a
// clear yes (older home, unreachable, junk) falls back to the classic card.
test("homeSupportsSigninFirst: only a home that advertises the contract", () => {
  assert.equal(homeSupportsSigninFirst({ join_return: JOIN_RETURN_VERSION }), true);
  assert.equal(homeSupportsSigninFirst({ join_return: 3, spaces: true }), true);
  assert.equal(homeSupportsSigninFirst({ join_return: 1 }), false, "the pre-\u2026-menu home");
  assert.equal(homeSupportsSigninFirst({ spaces: true }), false, "an older home without the flag");
  assert.equal(homeSupportsSigninFirst({ join_return: "2" }), false);
  assert.equal(homeSupportsSigninFirst(null), false, "unreachable / timed out");
  assert.equal(homeSupportsSigninFirst("nope"), false);
});

test("stash key is stable", () => assert.equal(PREJOIN_STASH_KEY, "lchat_prejoin"));
