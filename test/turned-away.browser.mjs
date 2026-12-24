// 🤖 turned-away.browser.mjs: someone a space has signed out is told so, can
// still read what's here, and nobody else ever sees that line. In a real
// browser against a real space. Not part of `npm test`; run it when connecting,
// starting up or the composer change:
//
//   go build -o /tmp/lchat ./cmd/lchat
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> node test/turned-away.browser.mjs /tmp/lchat
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
// LCHAT_SHOTS=<folder> keeps pictures; ONLY=<words> runs the cases with those
// words in their name. The rules themselves: test/turnedaway.test.mjs.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import * as C from "../web/static/crypto.js";

const LINE = "This space has signed you out. To come back, ask one of its admins for a new invite.";
const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node test/turned-away.browser.mjs <lchat binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const SPACE = `http://localhost:${port}`, ADMIN = "turned-away-test", SHOTS = process.env.LCHAT_SHOTS;
const dir = mkdtempSync(path.join(tmpdir(), "eleven-turned-away-"));
let space;
const start = () => { space = spawn(bin, [], { stdio: "ignore", env: { ...process.env, LCHAT_HOME_ORIGIN: "off", ADDR: `127.0.0.1:${port}`, LCHAT_DB: path.join(dir, "space.db"), LCHAT_ADMIN_TOKEN: ADMIN } }); };
const stop = () => new Promise((done) => { space.once("exit", done); space.kill("SIGKILL"); });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, read, ok = Boolean) {
  let last;
  for (let t = 0; t < 150; t++) {
    try { if (ok(last = await read())) return last; } catch (e) { last = e.message; }
    await sleep(100);
  }
  assert.fail(what + ": " + JSON.stringify(last));
}
const post = async (p, body, admin) => {
  const r = await fetch(SPACE + p, { method: "POST", headers: { "Content-Type": "application/json", ...(admin && { Authorization: "Bearer " + ADMIN }) }, body: JSON.stringify(body) });
  return { status: r.status, ...(await r.json().catch(() => ({}))) };
};
const me = async (token) => (await fetch(SPACE + "/api/me?token=" + token)).json();
const admitted = async () => (await fetch(SPACE + "/api/version")).ok;

// member: somebody in the space, with chats to read, and a browser showing them.
async function member() {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash }, true);
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  const kp = await C.generateUserKeypair();
  await post("/api/pubkey", { token, public_key: kp.publicKey });
  const { user_id } = await me(token), threads = [];
  for (const name of ["Rota", "Basses"]) {
    const gk = await C.generateKey();
    const { thread_id } = await post("/api/threads", { token, kind: "group", name_blob: await C.encrypt(gk.key, { name }), members: [{ user_id, wrapped: await C.wrapThreadKey(gk.b64, kp.publicKey) }] });
    threads.push({ id: thread_id, name, key: gk.b64 });
  }
  const session = { token, userPub: kp.publicKey, userPriv: kp.privateKey, name: "Sam" };
  const page = await (await browser.newContext()).newPage();
  page.setDefaultTimeout(15000);
  await page.goto(SPACE + "/api/version");
  await page.evaluate(([s, t]) => { localStorage.setItem("lchat_session", JSON.stringify(s)); localStorage.setItem("lchat_active", t); }, [session, threads[1].id]);
  await page.goto(SPACE);
  const composer = page.locator(".chatapp-root .composer .composer-input");
  await composer.click();
  for (const text of ["Rehearsal at seven", "I will bring cake"]) { await page.keyboard.type(text); await page.keyboard.press("Enter"); }
  await until("sent", () => page.locator(".chatapp-feed .msg").count(), (n) => n === 2);
  await page.reload(); // the next load paints from this browser's own copy
  await until("read back", () => page.locator(".chatapp-feed .msg").count(), (n) => n === 2);
  await until("connected", () => page.evaluate(async () => (await import("/static/shellstate.js")).ws?.readyState), (s) => s === 1);
  await sleep(1500); // the copy is written a moment after
  return { session, user_id, threads, page, composer };
}
const drop = (page) => page.evaluate(async () => (await import("/static/shellstate.js")).ws.close());
const remove = async (who) => assert.equal((await post(`/api/admin/users/${who.user_id}/remove`, { member: true }, true)).status, 200);
const bar = (page) => page.locator(".dm-closed-bar.signed-out"), above = (page) => page.locator("#signed-out-line");
const shown = async (page) => (await bar(page).isVisible()) || (await above(page).isVisible());
const readable = async (page) => {
  assert.deepEqual(await page.locator(".chatapp-feed .msg").evaluateAll((all) => all.map((m) => /Rehearsal at seven|I will bring cake/.exec(m.innerText)?.[0])), ["Rehearsal at seven", "I will bring cake"]);
  assert.match(await page.locator("#thread-list").evaluate((l) => l.textContent), /Basses[^]*Rota|Rota[^]*Basses/);
};
// quiet: long enough to have been told several times over, and nothing said.
const quiet = async (page, ms = 7000) => { for (let t = 0; t < ms; t += 250) { assert.equal(await shown(page), false, "the line is showing"); await sleep(250); } };

const cases = {
  "removed with a chat open: told, in the composer's place, and can still read": async () => {
    const who = await member(), { page, composer } = who;
    await page.locator("#menu-btn").click();
    assert.equal(await page.locator("#menu-about").isVisible(), true);
    assert.equal(await page.locator("#menu-save").isVisible(), false, "there's no home server to save to");
    await page.locator("#menu-btn").click();
    await composer.click();
    await page.keyboard.type("Who has the keys?");
    let sockets = 0;
    page.on("websocket", () => sockets++);
    await remove(who); // the space hangs up, and that's how the page hears
    await bar(page).waitFor({ timeout: 6000 });
    assert.equal(sockets, 1, "one try, which is refused");
    assert.equal(await bar(page).innerText(), LINE);
    assert.equal(await bar(page).locator("button").count(), 0);
    assert.equal(await above(page).isVisible(), false, "once is enough");
    assert.equal(await composer.isVisible(), false);
    assert.equal(await composer.evaluate((c) => c.textContent), "Who has the keys?", "what they were typing is kept");
    await readable(page);
    await sleep(3500);
    assert.equal(await page.locator("#conn-status").isVisible(), false, "it isn't reconnecting");
    assert.equal(sockets, 1, "nor trying to");
    // Another chat, and back.
    for (const { name } of who.threads) {
      await page.locator("#thread-list").getByText(name, { exact: true }).click();
      await until(name, () => page.locator("#thread-title, .thread-header").first().innerText(), (t) => t.includes(name));
      assert.equal(await bar(page).innerText(), LINE);
      assert.equal(await page.locator(".chatapp-root .composer").first().isVisible(), false);
    }
    // Opened again later.
    await page.reload();
    await bar(page).waitFor();
    await readable(page);
    await page.setViewportSize({ width: 390, height: 844 });
    await page.locator("#back-btn").click();
    assert.equal(await above(page).innerText(), LINE);
    assert.equal(await page.locator("#thread-list").isVisible(), true);
  },
  "nothing kept here to read: still told": async () => {
    const who = await member();
    await remove(who);
    const page = await (await browser.newContext()).newPage();
    await page.goto(SPACE + "/api/version");
    await page.evaluate((s) => localStorage.setItem("lchat_session", JSON.stringify(s)), who.session);
    await page.goto(SPACE);
    await above(page).waitFor();
    assert.equal(await above(page).innerText(), LINE);
  },
  "a space that's down says nothing, and comes back": async () => {
    const { page } = await member();
    await stop();
    await quiet(page);
    assert.equal(await page.locator("#conn-status").innerText(), "Reconnecting…");
    await readable(page);
    start();
    await until("connected again", () => page.locator("#conn-status").isVisible(), (v) => !v);
    assert.equal(await shown(page), false);
  },
  "no other answer will do, even to someone who has been removed": async () => {
    const who = await member(), { page } = who;
    let answer;
    await page.route("**/api/me?*", (r) => answer(r));
    const html = (status) => (r) => r.fulfill({ status, contentType: "text/html", body: "<h1>Sorry</h1>" });
    answer = html(403);
    await remove(who);
    await drop(page);
    for (const other of [answer, html(502), (r) => r.fulfill({ status: 503, json: { error: "db error" } }), (r) => r.fulfill({ status: 200, contentType: "text/html", body: "<h1>Waking up</h1>" }), (r) => r.abort()]) {
      answer = other;
      await quiet(page, 3000);
    }
    await page.unroute("**/api/me?*");
    await bar(page).waitFor();
  },
  "only this browser's token has gone: it goes back to the list's, and says nothing": async () => {
    const { page, session } = await member();
    const { token: own } = await post("/api/device/token", { token: session.token });
    await page.evaluate(([s, own]) => {
      localStorage.setItem("lchat_list_token", JSON.stringify({ token: s.token, pub: s.userPub, used: false }));
      localStorage.setItem("lchat_session", JSON.stringify({ ...s, token: own }));
    }, [session, own]);
    await page.reload();
    await until("connected", () => page.evaluate(async () => (await import("/static/shellstate.js")).ws?.readyState), (s) => s === 1);
    await post("/api/device/signout", { token: own });
    await drop(page);
    const now = await until("another token", () => page.evaluate(() => JSON.parse(localStorage.getItem("lchat_session")).token), (t) => t !== own && t !== session.token);
    assert.equal((await me(now)).user_id !== undefined, true);
    await until("connected", () => page.evaluate(async () => (await import("/static/shellstate.js")).ws?.readyState), (s) => s === 1);
    await quiet(page, 2000);
    await readable(page);
  },
  "a page inside an app: it stops, and doesn't load itself over and over": async () => {
    const who = await member(), { session, threads } = who, open = [];
    // As the apps seed one (FeedWebCache.swift, CommandHost.swift).
    for (const extra of [{ view: "interface", app: "todo" }, { mode: "command" }]) {
      const page = await (await browser.newContext()).newPage();
      page.seen = { loads: 0, sockets: 0 };
      page.on("load", () => page.seen.loads++);
      page.on("websocket", () => page.seen.sockets++);
      await page.addInitScript((seed) => { window.__lchatEmbed = seed; },
        { token: session.token, name: "Sam", myUserId: who.user_id, threadId: threads[1].id, threadKey: threads[1].key, ...extra });
      await page.goto(SPACE);
      await until("connected", () => page.evaluate(async () => (await import("/static/shellstate.js")).ws?.readyState), (s) => s === 1);
      open.push(page);
    }
    await remove(who);
    for (const page of open) await drop(page);
    await sleep(6000);
    for (const page of open) {
      assert.deepEqual(page.seen, { loads: 1, sockets: 2 }, "one more try, which is refused");
      assert.equal(await above(page).isVisible(), false);
      // Opened again while it's refused, as the app does with a page it lost.
      await page.reload();
      await sleep(3000);
      assert.equal(page.seen.loads, 2);
    }
  },
  "signed out here, in another tab: this one isn't told to ask an admin": async () => {
    const { page, session } = await member();
    await post("/api/device/signout", { token: session.token });
    await page.evaluate(() => localStorage.removeItem("lchat_session"));
    const loaded = page.waitForEvent("load");
    await drop(page);
    await loaded;
    await quiet(page, 1500);
    assert.equal(await page.locator("#thread-list").count(), 0);
  },
};
if (SHOTS) cases["pictures"] = async () => {
  const who = await member(), { page } = who;
  await remove(who);
  await drop(page);
  await bar(page).waitFor();
  for (const [size, width, height] of [["desktop", 1280, 800], ["phone", 390, 844]]) {
    await page.setViewportSize({ width, height });
    for (const colorScheme of ["light", "dark"]) {
      await page.emulateMedia({ colorScheme });
      await sleep(300);
      await page.screenshot({ path: path.join(SHOTS, `web-signedout-chat-${size}-${colorScheme}.png`) });
      if (size === "desktop") continue;
      await page.locator("#back-btn").click();
      await sleep(300);
      await page.screenshot({ path: path.join(SHOTS, `web-signedout-list-${size}-${colorScheme}.png`) });
      await page.locator("#thread-list").getByText("Basses", { exact: true }).click();
      await sleep(300);
    }
  }
};

start();
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
let failed = 0;
try {
  await until("the space", admitted);
  for (const [name, run] of Object.entries(cases)) {
    if (process.env.ONLY && !name.includes(process.env.ONLY)) continue;
    try { await run(); console.log("ok   " + name); }
    catch (err) { failed++; console.log("FAIL " + name + "\n" + err.stack); }
    for (const c of browser.contexts()) await c.close();
  }
} finally {
  await browser.close();
  space.kill();
  rmSync(dir, { recursive: true, force: true });
}
process.exit(failed ? 1 : 0);
