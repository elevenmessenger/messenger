// 🤖 twokeys.test.mjs: when a saved key counts as having stopped working, who
// is asked, and what the question says. In a real browser: two-keys.browser.mjs.
import test from "node:test";
import assert from "node:assert/strict";
import { limitTo, originOf, savedHasStopped, TWO_KEYS_WORDS, wordsFor } from "../web/static/twokeys.js";

const URL_ = "https://choir.test";
const entry = (token, url = URL_) => ({ url, name: "Choir", credentials: { token, userPub: "p" + token, userPriv: "k" + token } });
const res = (status, body) => ({ status, json: async () => { if (typeof body === "string") throw new Error("not json"); return body; } });
const YES = res(200, { user_id: "u" }), NO = res(403, { error: "not a member" });
// space: answers each token with what's given, and records who was asked what.
function space(answers) {
  const asked = [];
  const fetch = async (url, opts) => {
    asked.push({ url, opts });
    const a = answers[new URL(url).searchParams.get("token")];
    if (a === "hangs") return new Promise((_, no) => opts.signal.addEventListener("abort", () => no(opts.signal.reason)));
    if (a instanceof Error) throw a;
    return a;
  };
  return { asked, fetch, patience: 60 };
}

test("stopped only when the space refuses the saved key and takes this one", async () => {
  assert.equal(await savedHasStopped(entry("old"), entry("new"), space({ old: NO, new: YES })), true);
  assert.equal(await savedHasStopped(entry("old"), entry("new"), space({ old: YES, new: YES })), false);
});

const unsure = {
  "another refusal": res(403, { error: "invalid invite" }), "a page, not an answer": res(403, "<html>"),
  "the right words with the wrong status": res(401, { error: "not a member" }), "gone": res(404, { error: "not found" }),
  "a server error": res(500, { error: "not a member" }), "busy": res(503, { error: "db error" }),
  "said with a 200": res(200, { error: "not a member" }), "nothing at all": res(403, null),
  "offline, asleep, or too old to answer us": new TypeError("Failed to fetch"), "no answer in time": "hangs",
};
for (const [what, answer] of Object.entries(unsure)) test("can't tell, so not stopped: " + what, async () => {
  assert.equal(await savedHasStopped(entry("old"), entry("new"), space({ old: answer, new: YES })), false, "the saved key");
  const s = space({ old: NO, new: answer });
  assert.equal(await savedHasStopped(entry("old"), entry("new"), s), false, "this browser's key");
  assert.equal(s.asked.length, 1, "and the list's token stayed here");
});

test("this browser's key has stopped too: the list's token isn't sent", async () => {
  const s = space({ old: NO, new: NO });
  assert.equal(await savedHasStopped(entry("old"), entry("new"), s), false);
  assert.deepEqual(s.asked.map((a) => a.url), [URL_ + "/api/me?token=new"]);
});

test("asked at the saved address and nowhere else, with nothing extra", async () => {
  const s = space({ "o&d=": NO, new: YES }), at = URL_ + ":8443/some/where?x=1";
  assert.equal(await savedHasStopped(entry("o&d=", at), entry("new", at), s), true);
  assert.deepEqual(s.asked.map((a) => a.url), [URL_ + ":8443/api/me?token=new", URL_ + ":8443/api/me?token=o%26d%3D"]);
  for (const { opts } of s.asked) assert.deepEqual({ ...opts, signal: 0 },
    { credentials: "omit", cache: "no-store", redirect: "error", referrerPolicy: "no-referrer", signal: 0 });
  // An address that isn't the very one on the list, or isn't a web address.
  for (const [mine, theirs] of [[URL_, URL_ + ".evil.test"], [URL_, "https://choir.test@evil.test"], [URL_, URL_ + "/"], ["data:x", "data:x"], ["nope", "nope"]]) {
    const none = space({ old: NO, new: YES });
    assert.equal(await savedHasStopped(entry("old", mine), entry("new", theirs), none), false, theirs);
    assert.equal(none.asked.length, 0, theirs);
  }
});

test("originOf", () => {
  assert.equal(originOf("https://a.test/x#y"), "https://a.test");
  assert.equal(originOf("https://a.test; script-src *"), "");
  for (const no of ["", undefined, "a.test", "javascript:alert(1)", "blob:https://a.test/1"]) assert.equal(originOf(no), "");
});

test("the page's own limit names one plain host, whatever the link says", async () => {
  for (const [url, origin] of [["https://a.test/x", "https://a.test"], ["https://A-1.b.test:8443", "https://a-1.b.test:8443"], ["http://localhost:80", "http://localhost"], ["https://bücher.test", "https://xn--bcher-kva.test"]])
    assert.equal(limitTo(url), "connect-src 'self' " + origin);
  for (const url of ["https://*", "https://*:*", "https://*:8443", "https://*.evil.test", "https://a.*", "https://a;script-src", "https://a;connect-src", "https://a,b.test", "https://a'b", "https://a_b.test", "https://[::1]", "", undefined, null, "data:x"]) {
    assert.equal(limitTo(url), "connect-src 'self'", url);
    if (!url) continue;
    const s = space({ old: NO, new: YES });
    assert.equal(await savedHasStopped(entry("old", url), entry("new", url), s), false, url);
    assert.equal(s.asked.length, 0, "it can't be reached, so it isn't asked: " + url);
  }
});

test("the words name the space as the list does, once each, and read right without a name", () => {
  for (const which of Object.keys(TWO_KEYS_WORDS)) for (const saved of [entry("a"), { url: URL_ }, { url: URL_, name: "{Space} $& <b>" }]) {
    const w = wordsFor(which, saved);
    assert.deepEqual(Object.keys(w), Object.keys(TWO_KEYS_WORDS[which]));
    if (saved.name !== "{Space} $& <b>") assert.doesNotMatch(Object.values(w).join(" "), /[{}]/);
    assert.doesNotMatch(Object.values(w).join(" "), /—|passkey|undefined/);
  }
  assert.match(wordsFor("two", entry("a")).title, /Choir/);
  assert.match(wordsFor("two", { url: URL_, name: "{Space} $& <b>" }).title, /\{Space\} \$& <b>/);
  assert.match(wordsFor("two", { url: URL_ }).title, /this space/);
  assert.doesNotMatch(Object.values(wordsFor("dead", { url: URL_ })).join(" "), /(^|\. )this space/);
});
