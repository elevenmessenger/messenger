// 🤖 Tests for the per-space home choice (homeorigin.js): which sign-in page a
// space sends its person to, and the guard on a remembered "Sign in somewhere
// else" origin.  node --test test/homeorigin.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import {
  HOME_OVERRIDE_KEY, validHomeOrigin, pickHomeOrigin, homeOrigin, rememberHomeOrigin, isHomeOverridden,
} from "../web/static/homeorigin.js";

test("validHomeOrigin: bare https origins only (http for local dev)", () => {
  assert.equal(validHomeOrigin("https://home.example.org"), "https://home.example.org");
  assert.equal(validHomeOrigin("https://home.example.org/"), "https://home.example.org");
  assert.equal(validHomeOrigin("https://home.example.org:8443"), "https://home.example.org:8443");
  assert.equal(validHomeOrigin("http://localhost:8090"), "http://localhost:8090");
  assert.equal(validHomeOrigin("http://home.example.org"), "");
  assert.equal(validHomeOrigin("https://home.example.org/enroll"), "", "a path is not an origin");
  assert.equal(validHomeOrigin("https://home.example.org/?x=1"), "");
  assert.equal(validHomeOrigin("https://home.example.org/#joinret=x"), "");
  assert.equal(validHomeOrigin("https://u:p@home.example.org"), "");
  assert.equal(validHomeOrigin("javascript:alert(1)"), "");
  assert.equal(validHomeOrigin("home.example.org"), "", "the space side never guesses a scheme");
  assert.equal(validHomeOrigin(""), "");
  assert.equal(validHomeOrigin(null), "");
});

test("pickHomeOrigin: a valid remembered choice wins, else the default", () => {
  const DEF = "https://home.elevenmessenger.com";
  assert.equal(pickHomeOrigin("https://alt.example.org", DEF), "https://alt.example.org");
  assert.equal(pickHomeOrigin("", DEF), DEF);
  assert.equal(pickHomeOrigin("http://evil.example.org", DEF), DEF);
  assert.equal(pickHomeOrigin("", ""), "", "self-host: no home at all");
});

// The storage wrappers, against a tiny fake browser.
function fakeBrowser(defaultHome) {
  const store = new Map();
  globalThis.window = { __homeOrigin: defaultHome };
  globalThis.localStorage = {
    getItem: (k) => (store.has(k) ? store.get(k) : null),
    setItem: (k, v) => store.set(k, String(v)),
    removeItem: (k) => store.delete(k),
  };
  return store;
}

test("remember → homeOrigin → back to default clears the override", () => {
  const DEF = "https://home.elevenmessenger.com";
  const store = fakeBrowser(DEF);
  assert.equal(homeOrigin(), DEF);
  assert.equal(isHomeOverridden(), false);
  rememberHomeOrigin("https://alt.example.org");
  assert.equal(store.get(HOME_OVERRIDE_KEY), "https://alt.example.org");
  assert.equal(homeOrigin(), "https://alt.example.org");
  assert.equal(isHomeOverridden(), true);
  rememberHomeOrigin("https://evil.example.org/path"); // ignored — not an origin
  assert.equal(homeOrigin(), "https://alt.example.org");
  rememberHomeOrigin(DEF); // signed in at the default again
  assert.equal(store.has(HOME_OVERRIDE_KEY), false);
  assert.equal(homeOrigin(), DEF);
});

test("homeOrigin: an unsubstituted dev page has no default", () => {
  fakeBrowser("__HOME_ORIGIN__");
  assert.equal(homeOrigin(), "");
});
