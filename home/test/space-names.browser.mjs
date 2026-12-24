// 🤖 space-names.browser.mjs: a space made from home, and named inside it, goes
// by that name on home's list, and so do rows that were saved with no name. In a
// real browser, against a real home and a real space. Not part of `npm test`; run
// it when the spaces list, enrolment or the space's /api/group change:
//
//   go build -o /tmp/eleven-home ./home && go build -o /tmp/lchat ./cmd/lchat
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/space-names.browser.mjs /tmp/eleven-home /tmp/lchat
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
// The rules themselves: spacenames.test.mjs.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { randomSecret, deriveInvite } from "../../web/static/crypto.js";

const [homeBin, spaceBin] = process.argv.slice(2);
if (!homeBin || !spaceBin) { console.error("usage: node home/test/space-names.browser.mjs <home binary> <lchat binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const freePort = () => new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const [homePort, spacePort] = [await freePort(), await freePort()];
const HOME = `http://localhost:${homePort}`, SPACE = `http://localhost:${spacePort}`, ADMIN = "space-names-test";
const dir = mkdtempSync(path.join(tmpdir(), "eleven-names-"));
const running = [
  spawn(homeBin, ["-addr", `127.0.0.1:${homePort}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" }),
  spawn(spaceBin, [], { stdio: "ignore", env: { ...process.env, ADDR: `127.0.0.1:${spacePort}`, LCHAT_DB: path.join(dir, "space.db"), LCHAT_ADMIN_TOKEN: ADMIN, LCHAT_HOME_ORIGIN: HOME } }),
];
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// account: signed in at home, in a browser that opens this list.
async function account(servers) {
  // Home only talks to https: spaces. The one here is http, on this machine.
  const ctx = await browser.newContext({ bypassCSP: true });
  const page = await ctx.newPage();
  page.setDefaultTimeout(15000);
  page.errors = [];
  page.on("pageerror", (e) => page.errors.push(e.message));
  const cdp = await ctx.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal",
    hasResidentKey: true, hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true } });
  await page.goto(HOME);
  const made = await page.evaluate(async (servers) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const one = await core.runRegister();
    const dek = await c.generateDEK();
    const keys = { [one.credId]: await c.wrapDEK(dek, await c.kekFromPRF(one.prf)) };
    await core.putBlob(one.token, await c.sealBlob({ v: 1, servers }, dek, keys), "0");
    localStorage.setItem("home_last_signin", "passkey");
    return { token: one.token, dek: await c.exportDEK(dek) };
  }, servers);
  await page.reload();
  return { ctx, page, ...made };
}
const signIn = async (a) => {
  await a.page.click("#signin");
  await a.page.waitForSelector("#spaces li");
};
// stored: the list as home holds it, opened with the account's own key.
const stored = (a) => a.page.evaluate(async ([token, dek]) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  const got = await core.fetchBlob(token);
  return { version: got.version, ...(await c.openBlob(got.bytes, await c.importDEK(dek))) };
}, [a.token, a.dek]);
// elsewhere: another browser of theirs changes the list.
const elsewhere = (a, change) => a.page.evaluate(async ([token, dek, src]) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  const key = await c.importDEK(dek), got = await core.fetchBlob(token);
  const { obj, keys } = await c.openBlob(got.bytes, key);
  new Function("obj", src)(obj);
  await core.putBlob(token, await c.sealBlob(obj, key, keys), got.version);
}, [a.token, a.dek, change]);
const rows = (a) => a.page.$$eval("#spaces li .name", (all) => all.map((e) => e.textContent));
async function until(what, read, ok) {
  let last;
  for (let t = 0; t < 60; t++) { if (ok(last = await read())) return last; await sleep(100); }
  assert.fail(what + ": " + JSON.stringify(last));
}
const shows = (a, want) => until("the list says " + want.join(", "), () => rows(a), (r) => r.join() === want.join());
const saved = (a, want) => until("saved as " + want.join(", "), async () => (await stored(a)).obj.servers.map((s) => s.name || ""), (r) => r.join() === want.join());

// space: a made-up one, at https://<host>.test, that answers /api/group.
const creds = { token: "t", userPub: "p", userPriv: "k", name: "Paul" };
const entry = (host, more = {}) => ({ url: `https://${host}.test`, name: "", credentials: creds, ...more });
async function space(a, host, answer) {
  const asks = [];
  await a.ctx.route(`https://${host}.test/**`, async (route) => {
    asks.push(route.request().url());
    const r = typeof answer === "function" ? await answer() : answer;
    if (!r) return route.abort();
    await route.fulfill({ status: 200, headers: { "access-control-allow-origin": HOME }, json: r }).catch(() => { /* the page has gone */ });
  });
  return asks;
}
const quiet = async (a) => {
  assert.equal((await a.page.textContent("#vault-status")).trim(), "", "nothing is said about it");
  assert.deepEqual(a.page.errors, []);
};

const cases = {
  "made from home, then named inside it": async () => {
    const T = randomSecret(), inv = await deriveInvite(T);
    const mint = await fetch(SPACE + "/api/admin/key-invites", { method: "POST", headers: { Authorization: "Bearer " + ADMIN, "Content-Type": "application/json" },
      body: JSON.stringify({ label: "setup", kind: "setup", id: inv.id, wrapped: "", claim_hash: inv.claimHash }) });
    assert.ok(mint.ok, "the setup link was made: " + mint.status);
    const a = await account([{ url: SPACE, setup: `${SPACE}/join/setup#${T}`, setupAt: Date.now() }]);
    await signIn(a);
    await a.page.goto(`${SPACE}/join/setup?src=home#${T}`);
    const go = a.page.locator("#welcome-web");
    await Promise.race([go.click().catch(() => {}), until("enrolled", () => stored2(a), (s) => s)]);
    const list = await until("the space's key is saved", () => stored2(a), (s) => s && s[0].credentials);
    assert.equal(list[0].name || "", "", "the save came before the name");
    const who = list[0].credentials.token;
    const named = await fetch(SPACE + "/api/admin/group", { method: "POST", headers: { Authorization: "Bearer " + ADMIN, "Content-Type": "application/json" }, body: JSON.stringify({ name: "26 Voices" }) });
    assert.ok(named.ok && who, "named: " + named.status);
    await a.page.goto(HOME);
    await a.page.waitForFunction(() => ["#spaces li", "#signin"].some((q) => document.querySelector(q)?.offsetParent));
    if (!(await a.page.isVisible("#spaces li"))) await signIn(a);
    await shows(a, ["26 Voices"]);
    await saved(a, ["26 Voices"]);
    assert.equal((await stored(a)).obj.servers[0].credentials.token, who, "with the same key to it");
    await quiet(a);
  },
  "only a name somebody chose": async () => {
    const a = await account([entry("unnamed"), entry("sealed"), entry("mine", { name: "My own" }), { url: "https://waiting.test", name: "", setup: "https://waiting.test/join/setup#x" }]);
    const unnamed = await space(a, "unnamed", { name: "Eleven", name_set: false });
    const sealed = await space(a, "sealed", { name: "", name_set: false, sealed: true });
    const mine = await space(a, "mine", { name: "Something else", name_set: true });
    const waiting = await space(a, "waiting", { name: "Not yet", name_set: true });
    const before = await stored(a);
    await signIn(a);
    await until("both were asked", async () => unnamed.length && sealed.length, Boolean);
    await sleep(500);
    const now = await rows(a);
    assert.ok(!now.includes("Eleven") && !now.includes("Not yet") && now.includes("My own"), now.join());
    // (Signing in saves this browser's own key to the list, so not the version.)
    assert.deepEqual((await stored(a)).obj.servers, before.obj.servers, "no space was touched");
    assert.deepEqual([mine.length, waiting.length], [0, 0], "a named space, and one still being set up, aren't asked");
    assert.deepEqual([...new Set([...unnamed, ...sealed].map((u) => new URL(u).search))], [""], "and no token goes with it");
    await quiet(a);
  },
  "a space that's down or slow holds nothing up": async () => {
    const a = await account([entry("gone"), entry("slow"), entry("fine")]);
    let wake;
    const awake = new Promise((r) => { wake = r; });
    await space(a, "gone", null);
    await space(a, "slow", async () => { await awake; return { name: "Slow one", name_set: true }; });
    await space(a, "fine", { name: "Fine one", name_set: true });
    await signIn(a);
    await until("the one that answered has its name", () => rows(a), (r) => r.length === 3 && r.includes("Fine one"));
    await until("and it's saved", async () => (await stored(a)).obj.servers.map((s) => s.name), (n) => n[2] === "Fine one" && !n[0] && !n[1]);
    await quiet(a);
    wake();
    await until("the slow one follows", async () => (await stored(a)).obj.servers.map((s) => s.name), (n) => n[1] === "Slow one" && n[2] === "Fine one");
    await quiet(a);
  },
  "another browser's changes stay": async () => {
    const a = await account([entry("one"), entry("two"), entry("three", { name: "Three" })]);
    let answer;
    const held = new Promise((r) => { answer = r; });
    const one = await space(a, "one", async () => { await held; return { name: "One", name_set: true }; });
    await space(a, "two", async () => { await held; return { name: "Two", name_set: true }; });
    await signIn(a);
    await until("asked", async () => one.length, Boolean);
    await elsewhere(a, `obj.servers = obj.servers.filter((s) => s.url !== "https://two.test"); obj.servers[1].name = "Three, renamed"; obj.servers.push({ url: "https://four.test", name: "Four" });`);
    answer();
    await saved(a, ["One", "Three, renamed", "Four"]);
    await sleep(500);
    await saved(a, ["One", "Three, renamed", "Four"]);
    await quiet(a);
  },
  "a hostile name is only text": async () => {
    const a = await account([entry("bad")]);
    await space(a, "bad", { name: "<img src=x onerror=window.hit=1>\u202Etxt\n" + "x".repeat(200), name_set: true });
    await signIn(a);
    const [name] = await until("named", () => rows(a), (r) => r[0].startsWith("<img"));
    assert.equal([...name].length, 60);
    assert.ok(!/[\u202E\n]/.test(name));
    assert.equal(await a.page.evaluate(() => !!window.hit || !!document.querySelector("#spaces .name img")), false);
    await quiet(a);
  },
  // The page asks home two things after signing in, and each answer redraws the
  // list. Someone may be on a row by then.
  "a late answer from home leaves the keyboard where it was": async () => {
    const a = await account([entry("one", { name: "One" }), entry("two", { name: "Two" })]);
    const later = {};
    for (const [route, json] of [["features", { spaces: true }], ["spaces", { spaces: [], billing: { tiers: [] } }]]) {
      const held = new Promise((r) => { later[route] = r; });
      await a.ctx.route(HOME + "/api/" + route, async (r) => { await held; await r.fulfill({ json }).catch(() => { /* the page has gone */ }); });
    }
    await a.page.reload();
    await signIn(a);
    const on = () => a.page.evaluate(() => [document.activeElement.className, document.activeElement.closest("li")?.dataset.url]);
    const row = a.page.locator('#spaces li[data-url="https://two.test"]');
    for (const [route, button] of [["features", ".star"], ["spaces", ".row-archive"]]) {
      await row.locator(button).focus();
      const was = await on();
      await row.evaluate((li) => { li.dataset.drawn = "before"; });
      later[route]();
      await until("redrawn after " + route, () => row.getAttribute("data-drawn"), (v) => v === null);
      assert.deepEqual(await on(), was, "after " + route);
    }
    await quiet(a);
  },
  "the next star is saved, and the keyboard stays put": async () => {
    const a = await account([entry("one"), entry("two", { name: "Two" })]);
    let answer;
    const held = new Promise((r) => { answer = r; });
    await space(a, "one", async () => { await held; return { name: "One", name_set: true }; });
    await signIn(a);
    const on = () => a.page.evaluate(() => [document.activeElement.className, document.activeElement.closest("li")?.dataset.url]);
    await a.page.evaluate(() => [...document.querySelectorAll("#spaces li")].find((l) => l.dataset.url === "https://two.test").querySelector("button").focus());
    const was = await on();
    assert.equal(was[1], "https://two.test");
    answer();
    await until("named", () => rows(a), (r) => r.includes("One"));
    assert.deepEqual(await on(), was);
    await saved(a, ["One", "Two"]);
    await a.page.evaluate(() => [...document.querySelectorAll("#spaces li")].find((l) => l.dataset.url === "https://two.test").querySelector(".star").click());
    const { obj } = await until("the star is saved", () => stored(a), (g) => g.obj.servers.some((s) => s.url === "https://two.test" && s.starred));
    assert.deepEqual(obj.servers.map((s) => s.name).sort(), ["One", "Two"]);
    assert.deepEqual(a.page.errors, []);
  },
};
// stored2: stored, asked from outside the page (it may be on the space's side).
async function stored2(a) {
  const p = await a.ctx.newPage();
  try {
    await p.goto(HOME + "/api/features");
    return (await stored({ ...a, page: p })).obj.servers;
  } finally { await p.close(); }
}

const only = process.env.ONLY;
let failed = 0;
try {
  for (let t = 0; t < 50; t++) {
    try { await fetch(HOME); await fetch(SPACE + "/api/version"); break; } catch { await sleep(100); }
  }
  for (const [name, run] of Object.entries(cases)) {
    if (only && !name.includes(only)) continue;
    try { await run(); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n     " + e.message.split("\n").slice(0, 6).join("\n     ")); }
    for (const c of browser.contexts()) await c.close();
  }
} finally {
  await browser.close();
  for (const s of running) s.kill();
  rmSync(dir, { recursive: true, force: true });
}
process.exit(failed ? 1 : 0);
