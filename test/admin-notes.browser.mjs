// 🤖 admin-notes.browser.mjs: Admin's own chat: what's new is posted there by
// itself, tapping "What's new in …" opens it with that note in it, once, and its
// Settings button goes to Admin's page. In a real browser against a real space, with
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
  return { ctx, page, errors, id: user_id, kp, rota: thread_id, load };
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
// there: in Admin's chat, the note visible, and still one of it later.
async function there(page, id) {
  await until("Admin's chat", () => view(page), (v) => v === "admin");
  await until("the note", () => copies(page, id), (n) => n === 1);
  await until("it's shown", () => page.locator("#app-pane .msg").filter({ hasText: words(id) }).isVisible()); // a chat is hidden until it has settled
  await sleep(1200);
  assert.equal(await copies(page, id), 1, "one copy");
}

// knock: somebody asks to join with a link. Each from an address of their own,
// since the space only takes a few an hour from one.
let knocks = 0;
async function knock(link, who) {
  const kp = await C.generateUserKeypair(), blob = await C.sealForPub(who.kp.publicKey, { name: "Ines", note: "" });
  const r = await fetch(`${SPACE}/api/join-link/${link}/knock`, { method: "POST", headers: { "Content-Type": "application/json", "X-Forwarded-For": "192.0.2." + ++knocks }, body: JSON.stringify({ public_key: kp.publicKey, blobs: [{ admin_id: who.id, blob }] }) });
  assert.equal(r.status, 200);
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
    await until("Admin's chat", () => view(who.page), (v) => v === "admin");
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
    await until("Admin's chat", () => view(who.page), (v) => v === "admin");
    await who.page.goto("about:blank");
    await who.load("#notes=" + id);
    await there(who.page, id);
  },
  "what's new is there before anyone looks": async () => {
    const who = await person(), { page } = who, [old, mid, last] = notes.slice(-3).map((n) => n.id);
    const admin = await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.resolveAppThread("admin"));
    const count = () => execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 3000", `SELECT count(*) FROM messages WHERE thread_id='${admin}'`]).toString().trim();
    // This browser did it for an earlier version, which didn't have the last two:
    // what it wrote today is taken away again.
    await openAdmin(page);
    await until("the first visit noted", count, (n) => n === "1");
    execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 3000", `DELETE FROM messages WHERE thread_id='${admin}'`]);
    await page.evaluate((t) => localStorage.setItem("lchat_active", t), who.rota);
    await page.evaluate(async ([admin, ids]) => {
      const { emitAppEvent } = await import("/static/apps.js");
      await emitAppEvent(admin, { type: "admin.baseline", ids });
      localStorage.setItem("lchat_admin_notes", "an earlier one");
    }, [admin, notes.slice(0, -2).map((n) => n.id)]);
    await until("the earlier one", count, (n) => n === "1");
    await who.load();
    await until("both posted", count, (n) => n === "3");
    assert.notEqual(await view(page), "admin", "with another chat on screen");
    assert.equal(await page.evaluate(async (id) => !!(await import("/static/shellstate.js")).unread[id], admin), false, "news doesn't light the dot");
    await page.locator("#thread-list").getByText("Admin", { exact: true }).click();
    for (const id of [mid, last]) await there(page, id);
    assert.equal(await copies(page, old), 0);
    // They're found there the next time, and nothing is read after that until
    // the space is updated.
    await who.load();
    await until("looked", () => page.evaluate(() => localStorage.getItem("lchat_admin_notes")), (m) => m !== "an earlier one");
    let read = 0;
    page.on("request", (r) => { if (r.url().includes("/api/messages") && r.url().includes(admin) && r.url().endsWith("limit=200") && !r.url().includes("after=")) read++; });
    await page.evaluate((t) => localStorage.setItem("lchat_active", t), who.rota); // opening it would read it anyway
    await who.load();
    await sleep(2500);
    assert.equal(read, 0);
    await openAdmin(page);
    await until("Admin's chat", () => view(page), (v) => v === "admin");
    await sleep(1500);
    assert.equal(count(), "3");
  },
  "an admin's two browsers post it twice, and it's shown once": async () => {
    const who = await person(), { page } = who, id = notes.at(-1).id;
    await tap(who, id);
    await there(page, id);
    await page.evaluate(async (note) => {
      const { emitAppEvent } = await import("/static/apps.js"), s = await import("/static/shellstate.js"), { changelogParagraphs } = await import("/static/format.js");
      await emitAppEvent(s.activeId, { type: "admin.note", id: note.id, text: changelogParagraphs(note.text).join("\n\n") });
    }, notes.at(-1));
    await sleep(500);
    assert.equal(await copies(page, id), 1);
    await who.load();
    await openAdmin(page);
    await there(page, id);
  },
  "its Settings button": async () => {
    const who = await person(), { page } = who;
    const settings = page.getByRole("button", { name: "Settings", exact: true });
    assert.equal(await settings.count(), 0, "not in an ordinary chat");
    await openAdmin(page);
    await until("Admin's chat", () => view(page), (v) => v === "admin");
    assert.equal(await page.locator("#view-toggle").count(), 0, "nothing to switch to");
    assert.equal(await page.locator(".admin-root").count(), 0, "and no panel");
    await page.getByText("What’s new in Eleven is posted here, along with new reports and requests to join.").waitFor();
    await settings.press("Enter");
    await page.locator(".adminpage h1").first().waitFor();
    await page.goBack();
    await until("back", () => page.locator(".adminpage").count(), (n) => n === 0);
    assert.equal(await page.evaluate(() => document.activeElement.id), "admin-settings");
    await page.locator("#thread-list").getByText("Rota", { exact: true }).click();
    await until("Rota", () => view(page), (v) => v === "chat");
    assert.equal(await settings.count(), 0);
    // It goes when they stop being an admin.
    await openAdmin(page);
    await settings.waitFor();
    await post(`/api/admin/users/${who.id}/role`, { role: "member" }, true);
    await until("the button's gone", () => settings.count(), (n) => n === 0);
    assert.deepEqual(who.errors, []);
  },
  "a line for whoever's asking to join": async () => {
    const who = await person(), { page } = who;
    const { id: link } = await post("/api/admin/join-links", { label: "Basses" }, true);
    const admin = await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.resolveAppThread("admin"));
    const lit = () => page.evaluate(async (id) => !!(await import("/static/shellstate.js")).unread[id], admin);
    const open = (id) => page.evaluate(async (id) => (await import("/static/shellverbs.js")).verbs.openThread(id), id);
    const line = page.locator("#app-pane .msg", { hasText: "asking to join." });
    const count = () => +execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 3000", `SELECT count(*) FROM messages WHERE thread_id='${admin}'`]);
    await open(admin);
    await until("the first visit noted", count, (n) => n === 1); // admin.baseline
    await open(who.rota);
    await knock(link, who);
    await until("the dot", lit);
    await knock(link, who);
    await until("one line for both", count, (n) => n === 2);
    await knock(link, who);
    await sleep(4500);
    assert.equal(count(), 2, "none while that one's unread");
    // The dot is there after a reload too, and goes when they've been looked at.
    await who.load();
    await until("still lit", lit);
    await open(admin);
    await until("the line", () => line.count(), (n) => n === 1);
    assert.match(await line.innerText(), /2 people are asking to join\./);
    await until("read", lit, (l) => !l);
    await open(who.rota);
    await knock(link, who);
    await until("lit again", lit);
    await until("another line", count, (n) => n === 3);
    await open(admin);
    await until("how many", () => line.last().innerText(), (t) => t.includes("4 people are asking to join."));
    await line.last().getByRole("button", { name: "See who" }).click();
    const invites = () => until("Invites and links", () => page.locator(".adminpage-main h1").first().innerText(), (t) => t === "Invites and links");
    await invites();
    // Written while they're looking at the requests: it's been seen.
    await who.load("#admin/invites");
    await invites();
    await knock(link, who);
    await until("a third", count, (n) => n === 4);
    await sleep(500);
    assert.equal(await lit(), false);
    assert.deepEqual(who.errors, []);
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
