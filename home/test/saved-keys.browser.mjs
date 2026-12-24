// 🤖 saved-keys.browser.mjs: a space's saved key is never lost to a tab that
// hadn't heard about it, and what the person did in that tab still sticks. Two
// tabs of a real browser against a real home. Not part of `npm test`; run it
// when saving the list, enrolment or the list's own controls change:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> node home/test/saved-keys.browser.mjs /tmp/eleven-home
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
// The rules themselves: savedmerge.test.mjs.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { TWO_KEYS_WORDS, wordsFor } from "../web/static/twokeys.js";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node home/test/saved-keys.browser.mjs <home binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const HOME = `http://localhost:${port}`;
const dir = mkdtempSync(path.join(tmpdir(), "eleven-keys-"));
const server = spawn(bin, ["-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" });
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, read, ok) {
  let last;
  for (let t = 0; t < 60; t++) { if (ok(last = await read())) return last; await sleep(100); }
  assert.fail(what + ": " + JSON.stringify(last));
}

const errors = []; // anything a page threw
const NEW = "https://new.test", ONE = "https://one.test", TWO = "https://two.test";
const key = (who) => ({ token: "t-" + who, userPub: "p-" + who, userPriv: "k-" + who, name: "Sam" });
const stub = () => ({ url: NEW, setup: NEW + "/join/setup#abc", setupAt: Date.now() });
const others = () => [{ url: ONE, name: "One", credentials: key("one") }, { url: TWO, name: "Two", credentials: key("two") }];

// account: signed in, with this list open in a tab.
async function account(servers) {
  const ctx = await browser.newContext();
  const page = await ctx.newPage();
  page.setDefaultTimeout(15000);
  errors.length = 0;
  ctx.on("weberror", (e) => errors.push(e.error().message));
  const cdp = await ctx.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal",
    hasResidentKey: true, hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true } });
  await page.goto(HOME);
  const made = await page.evaluate(async (servers) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const one = await core.runRegister();
    const dek = await c.generateDEK();
    await core.putBlob(one.token, await c.sealBlob({ v: 1, servers }, dek, { [one.credId]: await c.wrapDEK(dek, await c.kekFromPRF(one.prf)) }), "0");
    localStorage.setItem("home_last_signin", "passkey");
    return { token: one.token, dek: await c.exportDEK(dek) };
  }, servers);
  await page.reload();
  await page.click("#signin");
  await page.waitForSelector("#spaces li");
  const a = { ctx, page, ...made };
  // Signing in saves this browser's own key to the list: wait for that.
  await until("signed in for good", () => stored(a), (g) => Object.keys(g.keys).some((k) => k.startsWith("device/")));
  await sleep(200);
  return a;
}
// stored: the list as home holds it, opened with the account's own key.
const stored = (a) => a.page.evaluate(async ([token, dek]) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  const got = await core.fetchBlob(token);
  return c.openBlob(got.bytes, await c.importDEK(dek));
}, [a.token, a.dek]);
const entryOf = async (a, url) => (await stored(a)).obj.servers.find((s) => s.url === url);

// enrol: the space's own save, in another tab, as its page hands it over.
async function enrol(a, entry) {
  const p = await a.ctx.newPage();
  const payload = { v: 1, nonce: "n", ret: entry.url, native: true, auto: true, entry };
  await p.goto(`${HOME}/enroll#${Buffer.from(JSON.stringify(payload)).toString("base64url")}`);
  return p;
}
const done = async (p) => { await p.waitForFunction(() => document.getElementById("badge").classList.contains("sealed")); await p.close(); };
const press = (a, url, sel, k) => a.page.locator(`#spaces li[data-url="${url}"] ${sel}`).press(k);
const settled = (a) => a.page.waitForFunction(() => document.getElementById("vault-status").textContent.trim() === "Saved.");

const cases = {
  "a star in a tab that still thinks the space isn't set up": async () => {
    const a = await account([stub(), ...others()]);
    await done(await enrol(a, { url: NEW, name: "26 Voices", credentials: key("new") }));
    await press(a, ONE, ".star", "Enter");
    await settled(a);
    const s = await entryOf(a, NEW);
    assert.deepEqual(s.credentials, key("new"), "the key to the new space");
    assert.equal(s.name, "26 Voices");
    assert.equal(s.setup, undefined, "it's been set up");
    assert.equal((await entryOf(a, ONE)).starred, true, "the star is saved");
  },
  "that space itself starred, and moved": async () => {
    const a = await account([...others(), stub()]);
    await done(await enrol(a, { url: NEW, name: "26 Voices", credentials: key("new") }));
    await press(a, NEW, ".drag-handle", "ArrowUp");
    await settled(a);
    assert.deepEqual((await stored(a)).obj.servers.map((s) => s.url), [ONE, NEW, TWO], "the new order is saved");
    await press(a, NEW, ".star", "Enter");
    await until("the star is saved", () => entryOf(a, NEW), (s) => s.starred);
    assert.deepEqual((await entryOf(a, NEW)).credentials, key("new"));
  },
  "that space archived, then deleted, there": async () => {
    const a = await account([...others(), stub()]);
    // The delete step asks the space whether this is its only admin. It isn't.
    await a.ctx.route("https://*.test/**", (r) => r.fulfill({ headers: { "access-control-allow-origin": HOME }, json: { role: "member" } }));
    await done(await enrol(a, { url: NEW, name: "26 Voices", credentials: key("new") }));
    await a.page.click(`#spaces li[data-url="${NEW}"] button[aria-label^="Archive"]`);
    const kept = await until("archived", () => entryOf(a, NEW), (s) => s.archived);
    assert.deepEqual(kept.credentials, key("new"), "archiving keeps the key");
    await a.page.click(".archived-open");
    await a.page.click("#archive .pill.danger-ink");
    await a.page.waitForSelector("#delete-arm", { state: "visible" });
    await a.page.fill("#delete-arm", await a.page.getAttribute("#delete-arm", "placeholder"));
    await a.page.click("#delete-access");
    await until("deleting it still deletes it", () => entryOf(a, NEW), (s) => !s);
    assert.equal((await stored(a)).obj.removed[0].url, NEW);
  },
  "a passkey taken off the account in that tab, then a star": async () => {
    const a = await account([stub(), ...others()]);
    // Home refuses to remove the only way to sign in, which this one is.
    await a.ctx.route("**/api/anchors/passkey/**", (r) => r.fulfill({ json: { ok: true } }));
    await done(await enrol(a, { url: NEW, name: "26 Voices", credentials: key("new") }));
    const before = Object.keys((await stored(a)).keys).length;
    // (The account menu's own item; opening the menu isn't what's tested.)
    await a.page.evaluate(() => document.getElementById("how-signin").click());
    await a.page.click('#methods-list [aria-haspopup="menu"]');
    await a.page.click('#methods-list [role="menuitem"]:has-text("Remove")');
    await a.page.click('#methods-list button:visible:has-text("Remove")');
    await a.page.click("#methods-confirm-passkey:visible", { timeout: 2000 }).catch(() => { /* confirmed at sign-in */ });
    await until("its key to the list is gone", () => stored(a), (g) => Object.keys(g.keys).length === before - 1);
    await a.page.click("#methods-back");
    await press(a, ONE, ".star", "Enter");
    await until("the star is saved", () => entryOf(a, ONE), (s) => s.starred);
    assert.deepEqual((await entryOf(a, NEW)).credentials, key("new"));
    assert.equal(Object.keys((await stored(a)).keys).length, before - 1, "and it stays gone");
  },
  "access replaced on purpose": async () => {
    const a = await account([{ ...others()[0], starred: true }, others()[1]]);
    const p = await enrol(a, { url: ONE, name: "", credentials: key("again") });
    await p.click(`text=${TWO_KEYS_WORDS.two.replace}`);
    await done(p);
    assert.deepEqual(await entryOf(a, ONE), { url: ONE, name: "One", starred: true, credentials: key("again") }, "the new key, the same name and star");
    await press(a, TWO, ".star", "Enter");
    await settled(a);
    assert.deepEqual((await entryOf(a, ONE)).credentials, key("again"), "a tab with the old key doesn't put it back");
    assert.equal((await entryOf(a, TWO)).starred, true);
  },
  "keeping what's saved": async () => {
    const a = await account(others());
    const p = await enrol(a, { url: ONE, name: "Fake", credentials: key("again") });
    await p.click(`text=${TWO_KEYS_WORDS.two.keep}`);
    await p.waitForSelector(`text=${TWO_KEYS_WORDS.kept.title}`);
    assert.deepEqual(await entryOf(a, ONE), others()[0]);
  },
  "a key that lands while another is being saved is asked about": async () => {
    const a = await account([stub()]);
    let raced = false;
    await a.ctx.route("**/api/blob", async (route) => {
      if (route.request().method() !== "PUT" || raced) return route.continue();
      raced = true;
      await a.page.evaluate(async ([token, dek, url, credentials]) => {
        const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
        const k = await c.importDEK(dek), got = await core.fetchBlob(token), { obj, keys } = await c.openBlob(got.bytes, k);
        obj.servers = [{ url, name: "First", credentials }];
        await core.putBlob(token, await c.sealBlob(obj, k, keys), got.version);
      }, [a.token, a.dek, NEW, key("first")]);
      await route.continue();
    });
    const p = await enrol(a, { url: NEW, name: "Second", credentials: key("second") });
    await p.waitForSelector(`text=${wordsFor("two", { url: NEW, name: "First" }).title}`);
    assert.deepEqual((await entryOf(a, NEW)).credentials, key("first"), "not replaced before they say so");
    await p.click(`text=${TWO_KEYS_WORDS.two.replace}`);
    await done(p);
    assert.deepEqual((await entryOf(a, NEW)).credentials, key("second"));
  },
  "saved again with no name, or with no key": async () => {
    const a = await account([...others(), { url: NEW, name: "26 Voices", archived: true, credentials: key("new") }]);
    await done(await enrol(a, { url: NEW, name: "", credentials: key("new") }));
    const want = { url: NEW, name: "26 Voices", archived: true, credentials: key("new") };
    assert.deepEqual(await entryOf(a, NEW), want);
    await done(await enrol(a, { url: NEW, name: "Fake" }));
    assert.deepEqual(await entryOf(a, NEW), want);
  },
  "two accounts in one browser, at the same version, each get their own list": async () => {
    const a = await account(others());
    const read = await a.page.evaluate(async (mine) => {
      const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
      const same = (x, y) => c.bytesToB64url(x) === c.bytesToB64url(y);
      const ours = await core.fetchBlob(mine), other = await core.runRegister();
      const theirs = await c.sealBlob({ v: 1, servers: [] }, await c.generateDEK(), { [other.credId]: "x" });
      for (let v = "0"; v !== ours.version;) v = await core.putBlob(other.token, theirs, v);
      const first = await core.fetchBlob(mine), second = await core.fetchBlob(other.token);
      return { version: first.version === second.version, ours: same(first.bytes, ours.bytes), theirs: same(second.bytes, theirs) };
    }, a.token);
    assert.deepEqual(read, { version: true, ours: true, theirs: true });
  },
};

const only = process.env.ONLY;
let failed = 0;
try {
  for (let t = 0; t < 50; t++) { try { await fetch(HOME); break; } catch { await sleep(100); } }
  for (const [name, run] of Object.entries(cases)) {
    if (only && !name.includes(only)) continue;
    try { await run(); assert.deepEqual(errors, []); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n     " + e.message.split("\n").slice(0, 14).join("\n     ")); }
    for (const c of browser.contexts()) await c.close();
  }
} finally {
  await browser.close();
  server.kill();
  rmSync(dir, { recursive: true, force: true });
}
process.exit(failed ? 1 : 0);
