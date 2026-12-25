// 🤖 dropped.browser.mjs: the connection drops while the chats are loading, and
// they open by themselves once it's back. In a real browser against a real
// space. Not part of `npm test`; run it when boot(), opening a chat, comeback.js
// or the inline scripts in web/pages/index.html change:
//
//   go build -o /tmp/lchat ./cmd/lchat
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> node test/dropped.browser.mjs /tmp/lchat
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed;
// ONLY=<words> runs the cases with those words in their name.
import assert from "node:assert/strict";
import * as C from "../web/static/crypto.js";
import { startSpace } from "./testservers.mjs";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node test/dropped.browser.mjs <lchat binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const ADMIN = "dropped-test", space = await startSpace(bin, { admin: ADMIN }), SPACE = space.url;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, read, ok = Boolean, seconds = 15) {
  let last;
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(100)) {
    try { if (ok(last = await read())) return last; } catch (e) { last = e.message; }
  }
  assert.fail(what + ": " + JSON.stringify(last));
}
const post = async (p, body, admin) => {
  const r = await fetch(SPACE + p, { method: "POST", headers: { "Content-Type": "application/json", ...(admin && { Authorization: "Bearer " + ADMIN }) }, body: JSON.stringify(body) });
  return r.json();
};
await until("the space is up", async () => (await fetch(SPACE + "/healthz")).ok);

// One person with two chats, the first with a message in it.
const inv = await C.deriveInvite(C.randomSecret());
await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash }, true);
const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
const kp = await C.generateUserKeypair();
await post("/api/pubkey", { token, public_key: kp.publicKey });
const { user_id } = await (await fetch(SPACE + "/api/me?token=" + token)).json();
async function chat(name, text) {
  const gk = await C.generateKey();
  const { thread_id } = await post("/api/threads", { token, kind: "group", name_blob: await C.encrypt(gk.key, { name }), members: [{ user_id, wrapped: await C.wrapThreadKey(gk.b64, kp.publicKey) }] });
  const ws = new WebSocket(SPACE.replace("http", "ws") + "/ws?token=" + token);
  await new Promise((r) => { ws.onopen = r; });
  ws.send(JSON.stringify({ type: "msg", thread_id, blob: await C.encrypt(gk.key, { text, uid: user_id }) }));
  await until(name + " has its message", async () => (await (await fetch(`${SPACE}/api/messages?token=${token}&thread=${thread_id}`)).json()).messages.length === 1);
  ws.close();
  return thread_id;
}
const rota = await chat("Rota", "Doors at seven"), choir = await chat("Choir", "Bring the blue folder");

const browser = await chromium.launch(process.env.LCHAT_CHROMIUM ? { executablePath: process.env.LCHAT_CHROMIUM } : {});
// open: a page on its way to Rota. at(path, nth) says what to do with each
// request: "drop" takes the whole connection away for a second and a half.
async function open(at, { before } = {}) {
  const ctx = await browser.newContext({ viewport: { width: 1100, height: 800 }, serviceWorkers: "block" });
  const page = await ctx.newPage(), seen = {}, loads = [];
  if (before) await page.addInitScript(before);
  await page.goto(SPACE + "/api/version");
  await page.evaluate(([s, t]) => { localStorage.setItem("lchat_session", JSON.stringify(s)); localStorage.setItem("lchat_active", t); },
    [{ token, userPub: kp.publicKey, userPriv: kp.privateKey, name: "Sam" }, rota]);
  page.on("framenavigated", () => loads.push(Date.now()));
  await page.route("**/*", async (route) => {
    const path = new URL(route.request().url()).pathname.replace(/^\/s\/[^/]+\//, "/static/");
    const what = at(path, seen[path] = (seen[path] || 0) + 1);
    if (what === "drop") { await ctx.setOffline(true); setTimeout(() => ctx.setOffline(false).catch(() => {}), 1500); }
    if (what === "lose") return route.abort("internetdisconnected");
    if (what === "break") return route.fulfill({ status: 500, body: "no" });
    return route.continue().catch(() => {});
  });
  await page.goto(SPACE + "/", { waitUntil: "commit" });
  return { ctx, page, seen, loads, feed: () => page.evaluate(() => document.querySelector(".chatapp-feed")?.innerText || document.body.innerText) };
}
const shows = (p, text) => until("the chat is on screen", p.feed, (t) => t.includes(text));

const CASES = {
  "the app's own scripts don't arrive": async () => {
    const p = await open((path, nth) => path === "/static/shell.js" && nth === 1 && "lose");
    await shows(p, "Doors at seven");
    assert.equal(p.loads.length, 2);
  },
  "a script it needs doesn't arrive": async () => {
    const p = await open((path, nth) => path === "/static/crypto.js" && nth === 1 && "lose");
    await shows(p, "Doors at seven");
  },
  "the connection drops before the list of chats": async () => {
    for (const lost of ["/api/pubkey", "/api/roster", "/api/threads"]) {
      const p = await open((path, nth) => path === lost && nth === 1 && "drop");
      await shows(p, "Doors at seven");
      assert.equal(p.loads.length, 2, lost);
      await p.ctx.close();
    }
  },
  "it drops before the open chat's messages": async () => {
    const p = await open((path, nth) => path === "/api/messages" && nth === 1 && "drop");
    await shows(p, "Doors at seven");
    assert.equal(p.loads.length, 1, "nothing is loaded again");
  },
  "a chat that was waiting doesn't open over another": async () => {
    let offline = true;
    const p = await open((path) => path === "/api/messages" && offline && "lose");
    await until("asked", () => p.seen["/api/messages"] > 0);
    await until("the list", () => p.page.locator("#thread-list").innerText(), (t) => t.includes("Choir"));
    offline = false;
    await p.page.locator("#thread-list").getByText("Choir").first().click();
    await shows(p, "Bring the blue folder");
    await sleep(5000);
    assert.match(await p.feed(), /Bring the blue folder/);
    assert.doesNotMatch(await p.feed(), /Doors at seven/);
  },
  "what the chats can open without is fetched afterwards": async () => {
    const parts = ["/api/apps", "/api/tiers", "/api/member-apps", "/api/space-thread"];
    const p = await open((path, nth) => parts.includes(path) && nth === 1 && "lose");
    await shows(p, "Doors at seven");
    await until("all asked for again", () => parts.filter((x) => !(p.seen[x] > 1)).join(), (left) => left === "");
    assert.equal(p.loads.length, 1);
  },
  "nothing is asked twice when nothing was lost": async () => {
    const p = await open(() => null);
    await shows(p, "Doors at seven");
    await sleep(3000);
    assert.deepEqual([p.loads.length, p.seen["/api/tiers"], p.seen["/api/version"], await p.page.evaluate(() => sessionStorage.getItem("lchat_started_again"))], [1, 1, undefined, null]);
  },
  "a fault that isn't the connection is left alone in the end": async () => {
    const p = await open((path) => path === "/api/threads" && "break");
    await until("five more tries", () => p.loads.length, (n) => n === 6, 45);
    await sleep(12000);
    assert.equal(p.loads.length, 6);
    assert.match(await p.feed(), /Your chats couldn’t be loaded\. They’ll open here once your space can be reached\. If they don’t, try reloading\./);
  },
  "a page inside an app doesn't load itself again": async () => {
    const p = await open((path) => path === "/static/shell.js" && "lose", { before: `window.__lchatEmbed = { token: "x", threadId: "y" }` });
    await sleep(4000);
    assert.equal(p.loads.length, 1);
  },
};

let failed = 0;
const wanted = Object.entries(CASES).filter(([name]) => !process.env.ONLY || name.includes(process.env.ONLY));
try {
  // Three at a time: most of a case is waiting.
  await Promise.all([0, 1, 2].map(async () => {
    for (let c; (c = wanted.shift());) {
      try { await c[1](); console.log("PASS  " + c[0]); }
      catch (e) { failed++; console.log("FAIL  " + c[0] + "\n      " + e.message); }
    }
  }));
} finally {
  await browser.close();
  await space.close();
}
process.exit(failed ? 1 : 0);
