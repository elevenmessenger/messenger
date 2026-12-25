// 🤖 admin-notes.browser.mjs: tapping "What's new in …" opens Admin on its Chat
// view with that note in it, once. In a real browser against a real space, with
// the real service worker handling the tap. Not part of `npm test`; run it when
// the service worker, the Admin app or opening a chat changes:
//
//   go build -o /tmp/lchat ./cmd/lchat
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> node test/admin-notes.browser.mjs /tmp/lchat
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed;
// ONLY=<words> runs the cases with those words in their name. What gets posted
// is in test/event-vectors/admin.json.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as C from "../web/static/crypto.js";
import { startSpace } from "./testservers.mjs";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node test/admin-notes.browser.mjs <lchat binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const ADMIN = "admin-notes-test", space = await startSpace(bin, { admin: ADMIN }), SPACE = space.url;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, read, ok = Boolean) {
  let last;
  for (let t = 0; t < 100; t++) {
    try { if (ok(last = await read())) return last; } catch (e) { last = e.message; }
    await sleep(100);
  }
  assert.fail(what + ": " + JSON.stringify(last));
}
const post = async (p, body, admin) => {
  const r = await fetch(SPACE + p, { method: "POST", headers: { "Content-Type": "application/json", ...(admin && { Authorization: "Bearer " + ADMIN }) }, body: JSON.stringify(body) });
  return r.json();
};

// person: somebody with one ordinary chat open, an admin unless told otherwise.
let notes;
async function person({ role = "admin", at = "" } = {}) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash }, true);
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  const kp = await C.generateUserKeypair();
  await post("/api/pubkey", { token, public_key: kp.publicKey });
  const { user_id } = await (await fetch(SPACE + "/api/me?token=" + token)).json();
  execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 3000", `UPDATE users SET role='${role}' WHERE id='${user_id}'`]);
  notes ||= (await (await fetch(SPACE + "/api/changelog?token=" + token)).json()).entries;
  const gk = await C.generateKey();
  const { thread_id } = await post("/api/threads", { token, kind: "group", name_blob: await C.encrypt(gk.key, { name: "Rota" }), members: [{ user_id, wrapped: await C.wrapThreadKey(gk.b64, kp.publicKey) }] });
  const ctx = await browser.newContext({ viewport: { width: 1100, height: 800 }, permissions: ["notifications"] });
  const page = await ctx.newPage(), errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(SPACE + "/api/version");
  await page.evaluate(([s, t]) => { localStorage.setItem("lchat_session", JSON.stringify(s)); localStorage.setItem("lchat_active", t); },
    [{ token, userPub: kp.publicKey, userPriv: kp.privateKey, name: "Sam" }, thread_id]);
  const load = async (hash = "") => {
    await page.goto(SPACE + "/" + hash);
    await until("connected", () => page.evaluate(async () => (await import("/static/shellstate.js")).ws?.readyState), (s) => s === 1);
  };
  await load(at);
  return { ctx, page, errors, rota: thread_id, load };
}
// tap: what the service worker does with a push, and then with a tap on it. A
// browser only lets a worker bring a page forward for a real tap, so that one
// step is stood in for; where it would open a page is handed back instead.
async function tap({ ctx }, note, { closed } = {}) {
  const sw = ctx.serviceWorkers()[0] || (await ctx.waitForEvent("serviceworker"));
  return sw.evaluate(async ([note, closed]) => {
    self.WindowClient.prototype.focus = async function () { return this; };
    let opened = null;
    self.clients.openWindow = async (to) => { opened = to; };
    if (closed) self.clients.matchAll = async () => [];
    const real = self.registration.showNotification;
    let shown;
    self.registration.showNotification = async (title, o) => { shown = { title, data: o.data, close() {} }; };
    await handlePush({ data: { json: () => ({ changelog: true, title: "What's new in Test", body: "…", note }) } });
    self.registration.showNotification = real;
    let done;
    const e = new Event("notificationclick");
    e.notification = shown;
    e.waitUntil = (p) => { done = p; };
    self.dispatchEvent(e);
    await done;
    return opened;
  }, [note, closed]);
}
const words = (id) => notes.find((n) => n.id === id).text.replace(/^🤖\s+/u, "").split("\n")[0].slice(0, 60);
const view = (page) => page.evaluate(async () => {
  const s = await import("/static/shellstate.js");
  return `${s.threadApp[s.activeId] || "chat"} ${document.getElementById("thread-view").dataset.appView || ""}`.trim();
});
const copies = (page, id) => page.locator("#app-pane .msg").filter({ hasText: words(id) }).count();
// Admin's own chat, not the page that /admin opens (test/admin-page.browser.mjs).
const openAdmin = (page) => page.evaluate(async () => {
  const { verbs } = await import("/static/shellverbs.js");
  await verbs.openThread(await verbs.resolveAppThread("admin"));
});
// there: on Admin's Chat view, the note visible, and still one of it later.
async function there(page, id) {
  await until("Admin's Chat view", () => view(page), (v) => v === "admin chat");
  await until("the note", () => copies(page, id), (n) => n === 1);
  assert.equal(await page.locator("#app-pane .msg").filter({ hasText: words(id) }).isVisible(), true);
  await sleep(1200);
  assert.equal(await copies(page, id), 1, "one copy");
}

const cases = {
  "never opened Admin: the note's there, and the ones before it aren't": async () => {
    const who = await person(), id = notes.at(-2).id;
    await tap(who, id);
    await there(who.page, id);
    assert.equal(await who.page.locator("#app-pane .msg").count(), 2, "that one and the one after it");
    assert.deepEqual(who.errors, []);
  },
  "opened Admin since the update, without seeing the note": async () => {
    const who = await person(), id = notes.at(-1).id;
    await openAdmin(who.page);
    await until("settings", () => view(who.page), (v) => v === "admin interface");
    await sleep(800); // everything is marked as seen
    await tap(who, id);
    await there(who.page, id);
    await tap(who, id);
    await there(who.page, id);
  },
  "Eleven was closed: the address says where to go": async () => {
    const who = await person(), id = notes.at(-1).id;
    const to = await tap(who, id, { closed: true });
    assert.equal(to, "/#notes=" + id);
    const page = who.page;
    await page.goto("about:blank");
    await who.load(to.slice(1));
    await there(page, id);
    assert.equal(await page.evaluate(() => location.hash), "", "a reload doesn't do it again");
  },
  "Eleven was closed with Admin open": async () => {
    const who = await person(), id = notes.at(-1).id;
    await openAdmin(who.page);
    await until("settings", () => view(who.page), (v) => v === "admin interface");
    await who.page.goto("about:blank");
    await who.load("#notes=" + id);
    await there(who.page, id);
  },
  "opened any other way, Admin still starts on its settings": async () => {
    const who = await person(), { page } = who, id = notes.at(-1).id;
    await tap(who, id);
    await there(page, id);
    await page.locator("#thread-list").getByText("Rota", { exact: true }).click();
    await until("Rota", () => view(page), (v) => v === "chat");
    await page.locator("#thread-list").getByText("Admin", { exact: true }).click();
    await until("settings", () => view(page), (v) => v === "admin interface");
    await tap(who, id);
    await there(page, id);
    await openAdmin(page); // from the chat it's already on
    await until("settings", () => view(page), (v) => v === "admin interface");
  },
  "on a phone": async () => {
    const who = await person(), id = notes.at(-1).id;
    await who.page.setViewportSize({ width: 390, height: 844 });
    await tap(who, id);
    await there(who.page, id);
  },
  "no longer an admin: stays put, and no Admin chat is made": async () => {
    const who = await person({ role: "member" });
    await tap(who, notes.at(-1).id);
    await sleep(1500);
    assert.equal(await view(who.page), "chat");
    assert.equal(await who.page.locator("#thread-list").getByText("Admin", { exact: true }).count(), 0);
  },
};

const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
let failed = 0;
try {
  for (let t = 0; t < 100; t++) { try { if ((await fetch(SPACE + "/api/version")).ok) break; } catch {} await sleep(100); }
  for (const [name, run] of Object.entries(cases)) {
    if (process.env.ONLY && !name.includes(process.env.ONLY)) continue;
    try { await run(); console.log("PASS  " + name); } catch (e) { failed++; console.log("FAIL  " + name + "\n      " + e.message); }
  }
} finally {
  await browser.close();
  await space.close();
}
process.exit(failed ? 1 : 0);
