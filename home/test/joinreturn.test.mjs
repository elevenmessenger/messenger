// Tests for the pre-join sign-in return helpers (joinreturn.js) — the guard
// that decides where a signed-in person may be redirected back to.
import test from "node:test";
import assert from "node:assert/strict";
import {
  parseJoinReturn, validJoinReturn, stashJoinReturn, readJoinReturnStash,
  parseJoinContext, cleanSpaceName, validIconDataURI, readJoinContextStash,
  withReturnMarks, validAltHome, forwardJoinURL, elevenHosted, joinWhereLine, parseClaimLink,
  JOIN_RETURN_KEY, joinReturnStatus, takeJoinReturn, peekJoinReturn, lapsedJoinLine,
  joinSwitched, stashJoinEmail, joinEmailMatches, emailFromLinkHash,
} from "../web/static/joinreturn.js";

const OK = "https://chat.example.com/join/abc?su=n1";

test("parseJoinReturn: the #joinret= fragment, decoded", () => {
  assert.equal(parseJoinReturn("#joinret=" + encodeURIComponent(OK)), OK);
  assert.equal(parseJoinReturn(""), "");
  assert.equal(parseJoinReturn("#claim=host"), "");
  assert.equal(parseJoinReturn("#joinret=%"), ""); // malformed encoding
});

test("validJoinReturn: https /join/ URLs only (http for localhost dev)", () => {
  assert.equal(validJoinReturn(OK), true);
  assert.equal(validJoinReturn("http://localhost:8080/join/abc?su=n"), true);
  assert.equal(validJoinReturn("http://127.0.0.1:8080/join/abc"), true);
  assert.equal(validJoinReturn("http://chat.example.com/join/abc"), false);
  assert.equal(validJoinReturn("https://chat.example.com/other"), false);
  assert.equal(validJoinReturn("https://u:p@chat.example.com/join/abc"), false);
  assert.equal(validJoinReturn("javascript:alert(1)"), false);
  assert.equal(validJoinReturn("not a url"), false);
});

test("stash round trip, expiry, tamper", () => {
  const now = 5_000_000;
  const s = stashJoinReturn(OK, now);
  assert.equal(readJoinReturnStash(s, now + 1000), OK);
  assert.equal(readJoinReturnStash(s, now + 61 * 60 * 1000), "");
  assert.equal(readJoinReturnStash(s, now - 1000), "");
  assert.equal(readJoinReturnStash("junk", now), "");
  assert.equal(readJoinReturnStash("", now), "");
  // A stash whose URL fails the guard reads as absent — validated on BOTH ends.
  assert.equal(readJoinReturnStash(stashJoinReturn("https://evil.example.com/x", now), now), "");
});

// ---- 🤖 sign-in-first invites ------------------------------------------------

const ICON = "data:image/jpeg;base64,/9j/AAAA+b==";

test("parseJoinContext: the return URL plus display-only name and photo", () => {
  const hash = "#joinret=" + encodeURIComponent(OK) + "&jn=" + encodeURIComponent("Book club & co") +
    "&ji=" + encodeURIComponent(ICON);
  assert.deepEqual(parseJoinContext(hash), { url: OK, name: "Book club & co", icon: ICON, askName: false, askNote: false });
  // parseJoinReturn still reads just the URL from the richer fragment.
  assert.equal(parseJoinReturn(hash), OK);
  // An old space page sends the URL alone.
  assert.deepEqual(parseJoinContext("#joinret=" + encodeURIComponent(OK)), { url: OK, name: "", icon: "", askName: false, askNote: false });
  assert.equal(parseJoinContext("#claim=x"), null);
  // A hostile icon is dropped; the rest survives.
  const bad = "#joinret=" + encodeURIComponent(OK) + "&ji=" + encodeURIComponent("https://evil.example.com/x.png");
  assert.equal(parseJoinContext(bad).icon, "");
});

test("cleanSpaceName: untrusted text — no controls, no bidi tricks, capped", () => {
  assert.equal(cleanSpaceName("  Book\n  club  "), "Book club");
  assert.equal(cleanSpaceName("a\u202eb\u0000c"), "abc");
  const long = cleanSpaceName("x".repeat(200));
  assert.equal(long.length, 60);
  assert.ok(long.endsWith("…"));
  assert.equal(cleanSpaceName(null), "");
  assert.equal(cleanSpaceName("<b>hi</b>"), "<b>hi</b>", "kept as text — rendered via textContent");
});

test("validIconDataURI: small raster data URIs only", () => {
  assert.equal(validIconDataURI(ICON), ICON);
  assert.equal(validIconDataURI("data:image/png;base64,AAAA"), "data:image/png;base64,AAAA");
  assert.equal(validIconDataURI("data:image/svg+xml;base64,AAAA"), "");
  assert.equal(validIconDataURI("data:image/png;base64,AA\"onerror=x"), "");
  assert.equal(validIconDataURI("data:image/png;base64," + "A".repeat(30000)), "");
  assert.equal(validIconDataURI("https://x.example.com/a.png"), "");
});

test("the context rides the stash, re-validated on read", () => {
  const now = 5_000_000;
  const s = stashJoinReturn(OK, now, { name: "Book club", icon: ICON });
  assert.deepEqual(readJoinContextStash(s, now), { url: OK, name: "Book club", icon: ICON, askName: false, askNote: false });
  assert.equal(readJoinReturnStash(s, now), OK);
  assert.equal(readJoinContextStash(s, now + 61 * 60 * 1000), null);
  // A tampered stash can't smuggle an SVG or an overlong name through.
  const forged = JSON.stringify({ v: 1, url: OK, at: now, name: "y".repeat(500), icon: "data:image/svg+xml;base64,AA" });
  const c = readJoinContextStash(forged, now);
  assert.equal(c.icon, "");
  assert.equal(c.name.length, 60);
});

test("withReturnMarks: app=1 alone for the app handoff", () => {
  const u = new URL(withReturnMarks("https://x.11ch.at/join/j?su=n", { app: true, key: true, home: "https://home.example.org" }));
  assert.equal(u.searchParams.get("app"), "1");
  assert.equal(u.searchParams.get("key"), null);
  assert.equal(u.searchParams.get("home"), null);
  assert.equal(u.searchParams.get("su"), "n");
});

test("withReturnMarks: key + home when signed in, anon alone otherwise", () => {
  const HOME = "https://home.example.org";
  assert.equal(withReturnMarks(OK, { key: true, home: HOME }),
    "https://chat.example.com/join/abc?su=n1&key=1&home=" + encodeURIComponent(HOME));
  assert.equal(withReturnMarks(OK, { key: false, home: HOME }),
    "https://chat.example.com/join/abc?su=n1&home=" + encodeURIComponent(HOME));
  assert.equal(withReturnMarks(OK, { anon: true, key: true, home: HOME }),
    "https://chat.example.com/join/abc?su=n1&anon=1");
  assert.equal(withReturnMarks("not a url", { anon: true }), "not a url");
});

test("validAltHome: a typed host or address → a bare https origin", () => {
  assert.equal(validAltHome("home.example.org"), "https://home.example.org");
  assert.equal(validAltHome("  https://home.example.org/  "), "https://home.example.org");
  assert.equal(validAltHome("home.example.org:8443"), "https://home.example.org:8443");
  assert.equal(validAltHome("http://localhost:8090"), "http://localhost:8090");
  assert.equal(validAltHome("http://home.example.org"), "", "no plain http off localhost");
  assert.equal(validAltHome("https://home.example.org/enroll"), "");
  assert.equal(validAltHome("https://home.example.org/?x=1"), "");
  assert.equal(validAltHome("https://u:p@home.example.org"), "");
  assert.equal(validAltHome("javascript:alert(1)"), "");
  assert.equal(validAltHome("intranet"), "", "a bare word isn't an address");
  assert.equal(validAltHome(""), "");
});

test("forwardJoinURL: the same return, handed to another home", () => {
  const ctx = { url: OK, name: "Book club", icon: "" };
  assert.equal(forwardJoinURL("https://alt.example.org", ctx),
    "https://alt.example.org/#joinret=" + encodeURIComponent(OK) + "&jn=Book%20club");
  // Round-trips through the other home's own parser.
  const back = parseJoinContext(new URL(forwardJoinURL("https://alt.example.org/", { ...ctx, icon: ICON })).hash);
  assert.deepEqual(back, { url: OK, name: "Book club", icon: ICON, askName: false, askNote: false });
  // 🤖 …and so does the name step's ask (contract v3).
  const asked = parseJoinContext(new URL(forwardJoinURL("https://alt.example.org", { ...ctx, askName: true, askNote: true })).hash);
  assert.equal(asked.askName, true);
  assert.equal(asked.askNote, true);
});

// 🤖 A space goes by its name on screen; the address appears only as the quiet
// anti-spoofing line, and only for a destination outside Eleven's own hosting.
test("elevenHosted: the fleet's own domains, https on the default port only", () => {
  assert.equal(elevenHosted("https://cnz.11ch.at/join/x"), true);
  assert.equal(elevenHosted("https://test-x.fi.dev.11ch.at/join/x"), true);
  assert.equal(elevenHosted("https://aqua-dune-54.spaces.elevenmessenger.com/join/x"), true);
  assert.equal(elevenHosted("https://11ch.at/join/x"), false, "the bare apex is the redirector, not a space");
  assert.equal(elevenHosted("https://evil11ch.at/join/x"), false, "suffix match is on a label boundary");
  assert.equal(elevenHosted("https://cnz.11ch.at.evil.com/join/x"), false);
  assert.equal(elevenHosted("https://try-abc.11relay.com/join/x"), false, "relays front arbitrary servers");
  assert.equal(elevenHosted("http://cnz.11ch.at/join/x"), false);
  assert.equal(elevenHosted("https://cnz.11ch.at:8443/join/x"), false);
  assert.equal(elevenHosted("not a url"), false);
});

test("joinWhereLine: silent for Eleven-hosted, one plain line otherwise", () => {
  assert.equal(joinWhereLine("https://cnz.11ch.at/join/abc?su=n"), "");
  assert.equal(joinWhereLine(OK), "This space lives at chat.example.com.");
  assert.equal(joinWhereLine("http://localhost:8080/join/abc"), "This space lives at localhost:8080.");
  assert.equal(joinWhereLine("garbage"), "");
  assert.ok(!joinWhereLine("https://abc.11ch.at/join/x").includes("11ch.at"), "a sqid address never reaches the card");
});

test("parseClaimLink: host + a cleaned, display-only name", () => {
  assert.deepEqual(parseClaimLink("#claim=CNZ.11ch.at"), { host: "cnz.11ch.at", name: "" });
  assert.deepEqual(parseClaimLink("#claim=cnz.11ch.at&jn=Book%20club"), { host: "cnz.11ch.at", name: "Book club" });
  assert.deepEqual(parseClaimLink("#claim=cnz.11ch.at&jn=%"), { host: "cnz.11ch.at", name: "" }, "malformed encoding drops the name only");
  assert.deepEqual(parseClaimLink("#claim=cnz.11ch.at&jn=a%E2%80%AEb"), { host: "cnz.11ch.at", name: "ab" }, "bidi controls stripped");
  assert.deepEqual(parseClaimLink("#claim=cnz.11ch.at:8443"), { host: "", name: "" }, "no ports");
  assert.deepEqual(parseClaimLink("#claim=cnz.11ch.at&x=1"), { host: "", name: "" });
  assert.deepEqual(parseClaimLink(""), { host: "", name: "" });
});

// 🤖 The cross-tab join return (Esther's lost invite): the email door's magic
// link opens a NEW tab, so the pending return lives in localStorage and is
// taken exactly once by whichever tab finishes signing in.
function fakeStore(init = {}) {
  const m = new Map(Object.entries(init));
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => { m.set(k, String(v)); },
    removeItem: (k) => { m.delete(k); },
    has: (k) => m.has(k),
  };
}
const HOUR = 60 * 60 * 1000;

test("joinReturnStatus: live within the hour, lapsed for a day after, then nothing", () => {
  const at = 10_000_000;
  const s = stashJoinReturn(OK, at, { name: "Book club" });
  assert.equal(joinReturnStatus(s, at + 1000).live.url, OK);
  assert.equal(joinReturnStatus(s, at + 1000).lapsed, null);
  assert.deepEqual(joinReturnStatus(s, at + HOUR + 1), { live: null, lapsed: { name: "Book club" } });
  assert.deepEqual(joinReturnStatus(s, at + 25 * HOUR + 1), { live: null, lapsed: null }, "a day-old lapse stays quiet");
  assert.deepEqual(joinReturnStatus(s, at - 1), { live: null, lapsed: null }, "a future stamp is never trusted");
  assert.deepEqual(joinReturnStatus(stashJoinReturn("https://evil.example.com/x", at), at + 2 * HOUR), { live: null, lapsed: null }, "a bad URL never earns a lapse line");
  assert.deepEqual(joinReturnStatus("junk", at), { live: null, lapsed: null });
});

test("takeJoinReturn: consumed once — a second tab reads nothing", () => {
  const now = 10_000_000;
  const shared = fakeStore({ [JOIN_RETURN_KEY]: stashJoinReturn(OK, now, { name: "Book club" }) });
  // Tab B (the magic link's new tab) and tab A (the invite's own tab) share
  // localStorage but each has its own sessionStorage.
  const tabB = [shared, fakeStore()];
  const tabA = [shared, fakeStore()];
  assert.equal(peekJoinReturn(tabA, now + 1000).url, OK, "both tabs can see it pending");
  const first = takeJoinReturn(tabB, now + 1000);
  assert.equal(first.live.url, OK);
  assert.equal(first.live.name, "Book club");
  assert.equal(shared.has(JOIN_RETURN_KEY), false, "taking removes it");
  assert.deepEqual(takeJoinReturn(tabA, now + 2000), { live: null, lapsed: null }, "the other tab can't take it again");
  assert.equal(peekJoinReturn(tabA, now + 2000), null);
});

test("takeJoinReturn: a tab parked before the move (sessionStorage) still finishes", () => {
  const now = 10_000_000;
  const session = fakeStore({ [JOIN_RETURN_KEY]: stashJoinReturn(OK, now) });
  const local = fakeStore();
  assert.equal(peekJoinReturn([local, session], now + 1).url, OK);
  assert.equal(takeJoinReturn([local, session], now + 1).live.url, OK);
  assert.equal(session.has(JOIN_RETURN_KEY), false);
});

test("takeJoinReturn: a lapsed return is cleared and reported, never followed", () => {
  const now = 10_000_000;
  const local = fakeStore({ [JOIN_RETURN_KEY]: stashJoinReturn(OK, now, { name: "Book club" }) });
  assert.deepEqual(takeJoinReturn([local], now + 2 * HOUR), { live: null, lapsed: { name: "Book club" } });
  assert.equal(local.has(JOIN_RETURN_KEY), false);
  assert.deepEqual(takeJoinReturn([local], now + 2 * HOUR), { live: null, lapsed: null }, "said once");
});

test("takeJoinReturn: a store that throws is skipped, not fatal", () => {
  const now = 10_000_000;
  const broken = { getItem() { throw new Error("denied"); }, removeItem() { throw new Error("denied"); } };
  const session = fakeStore({ [JOIN_RETURN_KEY]: stashJoinReturn(OK, now) });
  assert.equal(takeJoinReturn([broken, session], now + 1).live.url, OK);
  assert.equal(peekJoinReturn([broken], now), null);
});

test("lapsedJoinLine: names the space when it can, cleaned", () => {
  assert.equal(lapsedJoinLine("Book club"), "Joining Book club timed out. Open your invite link again to finish.");
  assert.equal(lapsedJoinLine(""), "Joining that space timed out. Open your invite link again to finish.");
  assert.equal(lapsedJoinLine("a‮b"), "Joining ab timed out. Open your invite link again to finish.");
});

// 🤖 Another tab's invite can overwrite the shared stash: a tab that set out
// to join A must ask before following B, never just go.
test("joinSwitched: only a known, different destination counts", () => {
  const B = "https://other.example.com/join/xyz?su=n2";
  assert.equal(joinSwitched(OK, B), true);
  assert.equal(joinSwitched(OK, OK), false);
  assert.equal(joinSwitched("", B), false, "a tab that never painted one adopts what's pending");
  assert.equal(joinSwitched(OK, ""), false);
});

// 🤖 The magic link's tab may carry the join on only for the address the
// join tab asked a code for, and only while that code could still work.
test("joinEmailMatches: same address (any case), fresh only", () => {
  const now = 50_000_000;
  const m = stashJoinEmail("  Esther@Example.com ", now);
  assert.equal(joinEmailMatches(m, "esther@example.com", now + 60_000), true);
  assert.equal(joinEmailMatches(m, "ESTHER@example.com", now + 60_000), true);
  assert.equal(joinEmailMatches(m, "someone@example.com", now + 60_000), false, "someone else's link carries nothing");
  assert.equal(joinEmailMatches(m, "esther@example.com", now + 21 * 60_000), false, "past the code's life");
  assert.equal(joinEmailMatches(m, "esther@example.com", now - 1), false, "a future stamp is never trusted");
  assert.equal(joinEmailMatches("", "esther@example.com", now), false);
  assert.equal(joinEmailMatches("junk", "esther@example.com", now), false);
  assert.equal(joinEmailMatches(stashJoinEmail("", now), "", now), false, "an empty address never matches");
});

test("emailFromLinkHash: the magic link's address, exactly its shape", () => {
  assert.equal(emailFromLinkHash("#email=esther%40example.com&code=123456"), "esther@example.com");
  assert.equal(emailFromLinkHash("#email=a%2Bb%40example.com&code=123456"), "a+b@example.com");
  assert.equal(emailFromLinkHash("#email=esther%40example.com&code=12345"), "", "a truncated code isn't the link");
  assert.equal(emailFromLinkHash("#email=%&code=123456"), "");
  assert.equal(emailFromLinkHash("#joinret=x"), "");
  assert.equal(emailFromLinkHash(""), "");
});
