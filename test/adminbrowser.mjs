// 🤖 adminbrowser.mjs: what the browser suites for Admin share: a space of
// their own, people in it, and a few things to do on the page
// (admin-page.browser.mjs says how to run one).
import { AsyncLocalStorage } from "node:async_hooks";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as C from "../web/static/crypto.js";
import { startSpace } from "./testservers.mjs";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node test/<suite>.browser.mjs <lchat binary>"); process.exit(2); }
export const ENGINE = process.env.LCHAT_BROWSER || "chromium";
const { [ENGINE]: engine } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
export const ADMIN = "admin-page-test", space = await startSpace(bin, { admin: ADMIN }), SPACE = space.url;
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export async function until(what, read, ok = Boolean) {
  let last;
  for (let t = 0; t < 100; t++) {
    try { if (ok(last = await read())) return last; } catch (e) { last = e.message; }
    await sleep(100);
  }
  assert.fail(what + ": " + JSON.stringify(last));
}
export const post = async (p, body, bearer) => {
  const r = await fetch(SPACE + p, { method: "POST", headers: { "Content-Type": "application/json", ...(bearer && { Authorization: "Bearer " + bearer }) }, body: JSON.stringify(body) });
  return r.json();
};
export const sql = (q) => execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 5000", q]);

// member: someone in the space, with one ordinary chat, on their own in it or
// with somebody they know. keyless: nobody has given them the space's key.
export async function member({ role = "admin", knows, keyless } = {}) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash }, ADMIN);
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  const kp = await C.generateUserKeypair();
  await post("/api/pubkey", { token, public_key: kp.publicKey });
  const { user_id } = await (await fetch(SPACE + "/api/me?token=" + token)).json();
  sql(`UPDATE users SET role='${role}' WHERE id='${user_id}'`);
  const gk = await C.generateKey();
  const { thread_id } = await post("/api/threads", { token, kind: "group", name_blob: await C.encrypt(gk.key, { name: "Rota" }), members: await Promise.all([{ id: user_id, kp }, ...(knows || [])].map(async (m) => ({ user_id: m.id, wrapped: await C.wrapThreadKey(gk.b64, m.kp.publicKey) }))) });
  founder ||= { token, key: await C.generateKey() };
  if (!keyless) await post("/api/instance-key", { token: founder.token, grants: [{ user_id, wrapped: await C.wrapThreadKey(founder.key.b64, kp.publicKey) }] });
  return { token, kp, id: user_id, thread: thread_id };
}
// founder: the first one in, who has the space's key to give to the others. A
// case can remove or demote its own people, so run makes this one first.
let founder = null;
// person: a member in a browser, with Rota open. browse: the same for someone
// who is already a member.
export const person = async ({ role, knows, ...opts } = {}) => browse(await member({ role, knows }), opts);
export async function browse(member, { at = "", name = "Sam", size = { width: 1200, height: 800 }, ...opts } = {}) {
  const who = { ...member };
  who.ctx = await browser.newContext({ viewport: size, ...(ENGINE === "chromium" && { permissions: ["notifications"] }), ...opts });
  const page = who.page = await who.ctx.newPage();
  who.errors = [];
  mine.getStore()?.push(page);
  // Firefox reports what a page was still fetching when it's left.
  page.on("pageerror", (e) => (ENGINE === "firefox" && e.message.startsWith("NetworkError")) || who.errors.push(e.message));
  await page.goto(SPACE + "/api/version");
  await page.evaluate(([s, t]) => { localStorage.setItem("lchat_session", JSON.stringify(s)); localStorage.setItem("lchat_active", t); },
    [{ token: who.token, userPub: who.kp.publicKey, userPriv: who.kp.privateKey, name }, who.thread]);
  who.load = async (hash = "") => {
    await page.goto("about:blank");
    await page.goto(SPACE + "/" + hash);
    await until("connected", () => page.evaluate(async () => (await import("/static/shellstate.js")).ws?.readyState), (s) => s === 1);
    await until("the chat", () => page.locator(".chatapp-feed").count());
  };
  await who.load(at);
  return who;
}
// report: a member's report about somebody, sealed to this admin. Its id.
// thread is the chat it's about, more is anything else in what was sent.
export async function report(admin, words, { from, about, thread = "", more } = {}) {
  from ||= await member({ role: "member" });
  about ||= await member({ role: "member" });
  const content = { v: 1, category: "spam", text: words, reported: { uid: about.id, name: "Finn" }, threadName: "", ...more };
  const { id } = await post("/api/reports", { token: from.token, reported_id: about.id, thread_id: thread, blobs: [{ admin_id: admin.id, blob: await C.sealForPub(admin.kp.publicKey, content) }] });
  assert.ok(id, "the report was taken");
  return id;
}

export const title = (page) => page.evaluate(() => [...document.querySelectorAll(".adminpage h1")].filter((x) => x.offsetParent).map((x) => x.textContent).at(-1) || null);
export const hash = (page) => page.evaluate(() => location.hash);
export const focused = (page) => page.evaluate(() => document.activeElement && document.activeElement.textContent.trim());
export const at = async (page, want) => { await until("on " + want, () => title(page), (t) => t === want); };
export const closed = (page) => until("Admin closed", () => page.locator(".adminpage").count(), (n) => n === 0);
export const link = (page, name) => page.locator(".adminpage-side a[data-topic]", { has: page.getByText(name, { exact: true }) });
export const ask = async (page, words) => {
  await page.locator(".composer .composer-input").click();
  await page.keyboard.type(words);
  await page.keyboard.press("Enter"); // takes the suggestion
  await page.keyboard.press("Enter");
};
export const palette = (page, id) => page.evaluate((id) => window.lchatPaletteRun("action", id), id);

// call them something: as their own browser would, once they'd opened Eleven.
export async function name(who, called) {
  const blob = await C.encrypt(founder.key.key, called);
  sql(`UPDATE users SET label_blob='${blob}' WHERE id='${who.id}'`);
  return Object.assign(who, { name: called });
}

// embedded: Admin as today's iPhone and Mac apps show it, the old panel in a
// page of theirs.
export async function embedded(who, at) {
  const embed = await who.page.evaluate(async () => {
    const { verbs } = await import("/static/shellverbs.js"), s = await import("/static/shellstate.js");
    const threadId = await verbs.resolveAppThread("admin");
    return { token: s.session.token, name: "Sam", threadId, threadKey: s.threadKeyB64[threadId], myUserId: s.myUserId, instanceKey: s.instanceKeyB64, view: "interface" };
  });
  const page = await who.ctx.newPage();
  await page.addInitScript((e) => {
    window.__lchatEmbed = e;
    window.webkit = { messageHandlers: new Proxy({}, { get: () => ({ postMessage: () => {} }) }) };
  }, embed);
  await page.goto(SPACE + "/" + at);
  return page;
}

const browser = await engine.launch({ executablePath: (ENGINE === "chromium" && process.env.LCHAT_CHROMIUM) || undefined });

// What was on screen when a case failed: some only fail once in a great many runs.
const mine = new AsyncLocalStorage(); // the pages of the case that's running
const onScreen = async (page) => {
  const text = await page.evaluate(() => (document.querySelector(".adminpage") || document.body).innerText).catch((e) => e.message);
  return `\n      ${page.url()}\n      ${text.replace(/\s+/g, " ").slice(0, 700)}`;
};

// run the cases, three at a time, or take the pictures instead.
export async function run(cases, pictures) {
  let failed = 0;
  try {
    await until("the space", async () => (await fetch(SPACE + "/api/version")).ok);
    sql("INSERT INTO config(key,value) VALUES('setup_complete','1') ON CONFLICT(key) DO UPDATE SET value='1'"); // no conversation about setting up
    if (process.env.LCHAT_SHOTS) await pictures(process.env.LCHAT_SHOTS);
    else {
      await member({ role: "member" });
      const waiting = Object.entries(cases).filter(([name]) => name.includes(process.env.ONLY || ""));
      const worker = async () => {
        for (let next; (next = waiting.shift());) {
          const [name, run] = next;
          const pages = [];
          try { await mine.run(pages, run); console.log("PASS  " + name); } catch (e) {
            failed++;
            console.log("FAIL  " + name + "\n      " + e.message + (await Promise.all(pages.map(onScreen))).join(""));
          }
        }
      };
      await Promise.all([worker(), worker(), worker()]);
    }
  } finally {
    await browser.close();
    await space.close();
  }
  process.exit(failed ? 1 : 0);
}
