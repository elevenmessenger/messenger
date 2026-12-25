// 🤖 admin-page.browser.mjs: Admin as a page of its own over the chats, in a
// real browser against a real space: every way in, the address, a phone's
// width, the keyboard, and losing the role while it's open. Also that a page
// inside the iPhone or Mac app still gets the panel. Not part of `npm test`;
// run it when Admin, its panel or the service worker changes:
//
//   go build -o /tmp/lchat ./cmd/lchat
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> node test/admin-page.browser.mjs /tmp/lchat
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed;
// LCHAT_BROWSER=webkit (Safari's engine) or firefox tries another one, without
// the one case only Chromium can run; ONLY=<words> runs the cases with those
// words in their name; LCHAT_SHOTS=<an existing folder> keeps pictures of the
// page instead of running the cases.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as C from "../web/static/crypto.js";
import { TOPICS, GONE } from "../web/static/admintopics.js";
import { startSpace } from "./testservers.mjs";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node test/admin-page.browser.mjs <lchat binary>"); process.exit(2); }
const ENGINE = process.env.LCHAT_BROWSER || "chromium";
const { [ENGINE]: engine } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const ADMIN = "admin-page-test", space = await startSpace(bin, { admin: ADMIN }), SPACE = space.url;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, read, ok = Boolean) {
  let last;
  for (let t = 0; t < 100; t++) {
    try { if (ok(last = await read())) return last; } catch (e) { last = e.message; }
    await sleep(100);
  }
  assert.fail(what + ": " + JSON.stringify(last));
}
const post = async (p, body, bearer) => {
  const r = await fetch(SPACE + p, { method: "POST", headers: { "Content-Type": "application/json", ...(bearer && { Authorization: "Bearer " + bearer }) }, body: JSON.stringify(body) });
  return r.json();
};
const sql = (q) => execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 5000", q]);

// member: someone in the space, with one ordinary chat, on their own in it or
// with somebody they know.
async function member({ role = "admin", knows } = {}) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash }, ADMIN);
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  const kp = await C.generateUserKeypair();
  await post("/api/pubkey", { token, public_key: kp.publicKey });
  const { user_id } = await (await fetch(SPACE + "/api/me?token=" + token)).json();
  sql(`UPDATE users SET role='${role}' WHERE id='${user_id}'`);
  const gk = await C.generateKey();
  const { thread_id } = await post("/api/threads", { token, kind: "group", name_blob: await C.encrypt(gk.key, { name: "Rota" }), members: await Promise.all([{ id: user_id, kp }, ...(knows || [])].map(async (m) => ({ user_id: m.id, wrapped: await C.wrapThreadKey(gk.b64, m.kp.publicKey) }))) });
  return { token, kp, id: user_id, thread: thread_id };
}
// person: a member in a browser, with Rota open. browse: the same for someone
// who is already a member.
const person = async ({ role, knows, ...opts } = {}) => browse(await member({ role, knows }), opts);
async function browse(member, { at = "", name = "Sam", size = { width: 1200, height: 800 }, ...opts } = {}) {
  const who = { ...member };
  who.ctx = await browser.newContext({ viewport: size, ...(ENGINE === "chromium" && { permissions: ["notifications"] }), ...opts });
  const page = who.page = await who.ctx.newPage();
  who.errors = [];
  page.on("pageerror", (e) => who.errors.push(e.message));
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
// report: a member's report about somebody, sealed to this admin.
async function report(admin, words, { from, about } = {}) {
  from ||= await member({ role: "member" });
  about ||= await member({ role: "member" });
  const content = { v: 1, category: "spam", text: words, reported: { uid: about.id, name: "Finn" }, threadName: "" };
  await post("/api/reports", { token: from.token, reported_id: about.id, thread_id: "", blobs: [{ admin_id: admin.id, blob: await C.sealForPub(admin.kp.publicKey, content) }] });
}

const title = (page) => page.evaluate(() => [...document.querySelectorAll(".adminpage h1")].filter((x) => x.offsetParent).map((x) => x.textContent).at(-1) || null);
const hash = (page) => page.evaluate(() => location.hash);
const focused = (page) => page.evaluate(() => document.activeElement && document.activeElement.textContent.trim());
const at = async (page, want) => { await until("on " + want, () => title(page), (t) => t === want); };
const closed = (page) => until("Admin closed", () => page.locator(".adminpage").count(), (n) => n === 0);
const link = (page, name) => page.locator(".adminpage-side a", { hasText: name });
const ask = async (page, words) => {
  await page.locator(".composer .composer-input").click();
  await page.keyboard.type(words);
  await page.keyboard.press("Enter"); // takes the suggestion
  await page.keyboard.press("Enter");
};
const palette = (page, id) => page.evaluate((id) => window.lchatPaletteRun("action", id), id);

// tap: what the service worker does with a push, then with a tap on it. A
// browser only lets a worker bring a page forward for a real tap, so that one
// step is stood in for; where it would open a page is handed back instead.
async function tap({ ctx }, data, shut) {
  const sw = ctx.serviceWorkers()[0] || (await ctx.waitForEvent("serviceworker"));
  return sw.evaluate(async ([data, shut]) => {
    self.WindowClient.prototype.focus = async function () { return this; };
    let opened = null, shown, done;
    self.clients.openWindow = async (to) => { opened = to; };
    if (shut) self.clients.matchAll = async () => [];
    self.registration.showNotification = async (title, o) => { shown = { title, data: o.data, close() {} }; };
    await handlePush({ data: { json: () => data } });
    const e = new Event("notificationclick");
    e.notification = shown;
    e.waitUntil = (p) => { done = p; };
    self.dispatchEvent(e);
    await done;
    return opened;
  }, [data, shut]);
}

// what's in a panel: its headings, and how many things there are to use.
const inside = (page, root) => page.evaluate((root) => {
  const el = document.querySelector(root);
  return { heads: [...el.querySelectorAll("h2")].map((x) => x.textContent), uses: el.querySelectorAll("input, select, textarea, button").length };
}, root);

const cases = {
  "every way in": async () => {
    const { page, errors } = await person();
    await ask(page, "/admin");
    await at(page, "Invites and links");
    assert.equal(await hash(page), "#admin");
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
    assert.equal(await hash(page), "");
    await palette(page, "admin");
    await at(page, "Invites and links");
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
    await page.locator("#new-chat").click();
    await page.locator(".list-row", { hasText: /^\W*Admin$/ }).click();
    await at(page, "Invites and links");
    assert.equal(await page.locator(".overlay").count(), 0);
    await until("Admin's chat, for its dot", () => page.locator("#thread-list").getByText("Admin", { exact: true }).count());
    assert.deepEqual(errors, []);
  },
  "/admin in the address bar": async () => {
    const { page } = await person();
    await page.goto(SPACE + "/admin");
    await at(page, "Invites and links");
    await page.goto(SPACE + "/admin#token=" + ADMIN);
    await until("the old page", () => page.locator("#console").isVisible());
    const other = await person({ role: "member" });
    await other.page.goto(SPACE + "/admin");
    await until("the old words", () => other.page.locator("#locked").isVisible());
  },
  "nothing's missing": async () => {
    const { page } = await person();
    await page.evaluate(async () => { const { verbs } = await import("/static/shellverbs.js"); await verbs.openThread(await verbs.resolveAppThread("admin")); });
    await until("the panel", () => page.locator("#interface-pane .admin-group").count());
    await sleep(1200);
    const panel = await inside(page, "#interface-pane .admin-root");
    await palette(page, "admin");
    await at(page, "Invites and links");
    await sleep(1200);
    assert.deepEqual(await inside(page, ".adminpage .admin-root"), panel);
    const seen = [];
    for (const t of TOPICS) {
      await link(page, t.title).click();
      await at(page, t.title);
      seen.push(...await page.evaluate(() => [...document.querySelectorAll(".adminpage .admin-group")].filter((g) => g.offsetParent).map((g) => g.querySelector("h2").textContent)));
      assert.equal(await page.locator(".adminpage .admin-preview").isVisible(), t.id === "profile");
    }
    assert.deepEqual([...seen].sort(), [...panel.heads].sort(), "each section once");
  },
  "a setting saves, and a half-written one is kept": async () => {
    const { page } = await person({ at: "#admin/profile" });
    await at(page, "Name and photo");
    const name = page.locator(".adminpage input[type=text]:visible").first();
    await until("loaded", () => page.locator(".adminpage textarea:visible").isVisible());
    await sleep(500);
    await name.fill("Harbour Choir");
    await link(page, "Server").click();
    await at(page, "Server");
    await link(page, "Name and photo").click();
    assert.equal(await name.inputValue(), "Harbour Choir");
    await page.locator(".adminpage button:visible", { hasText: "Save" }).first().click();
    await until("saved", () => page.getByText("Saved.", { exact: true }).isVisible());
    await page.reload();
    await at(page, "Name and photo");
    await until("still there", () => name.inputValue(), (v) => v === "Harbour Choir");
  },
  "the address, Back and Forward": async () => {
    const { page, load } = await person();
    await load("#admin/reports");
    await at(page, "Reports");
    await link(page, "Server").click();
    await at(page, "Server");
    assert.equal(await hash(page), "#admin/server");
    await page.goBack();
    await at(page, "Reports");
    await page.goForward();
    await at(page, "Server");
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
    await page.goBack();
    await at(page, "Server");
    await load("#admin/not-a-topic");
    await at(page, "Invites and links");
    await load("");
    await palette(page, "admin");
    await at(page, "Invites and links");
    await page.goBack();
    await closed(page);
  },
  "the keyboard, and what's behind": async () => {
    const { page } = await person();
    await page.locator(".composer .composer-input").click();
    await until("the loading cover to go", () => page.locator("#app-loading").count(), (n) => n === 0);
    await palette(page, "admin");
    await at(page, "Invites and links");
    assert.equal(await focused(page), "Invites and links");
    await page.locator(".adminpage-chats").focus();
    for (let i = 0; i < 40; i++) {
      await page.keyboard.press("Tab");
      const on = await page.evaluate(() => { const a = document.activeElement; return a === document.body || a.closest(".adminpage") ? "" : a.outerHTML.slice(0, 120); });
      assert.equal(on, "", "stays on the page");
    }
    await link(page, "Reports").focus();
    await page.keyboard.press("Enter");
    await at(page, "Reports");
    assert.equal(await focused(page), "Reports");
    assert.equal(await page.locator(".adminpage a[aria-current=page]").innerText(), "Reports");
    await page.locator(".adminpage-chats").focus();
    await page.keyboard.press("Enter");
    await closed(page);
    assert.ok(await page.evaluate(() => !!document.activeElement.closest(".composer")), "back in the message box");
    assert.equal(await page.evaluate(() => document.querySelectorAll("[inert]").length), 0);
  },
  "a sheet or a dialog opens over it": async () => {
    const { page } = await person({ at: "#admin" });
    await at(page, "Invites and links");
    const top = (sel) => page.evaluate((sel) => {
      const r = document.querySelector(sel).getBoundingClientRect(), hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
      return !hit.closest(".adminpage");
    }, sel);
    await page.locator(".adminpage button", { hasText: "Create admin invite" }).click();
    await until("the invite", () => page.getByText("Admin invite", { exact: true }).isVisible());
    await page.locator("button", { hasText: /^Done$/ }).click();
    await palette(page, "theme");
    await until("a sheet", () => page.locator(".overlay .sheet").isVisible());
    assert.equal(await top(".overlay .sheet"), true, "in front of the page");
    await page.keyboard.press("Escape");
    await at(page, "Invites and links");
  },
  "on a phone": async () => {
    const { page } = await person({ size: { width: 390, height: 844 } });
    await palette(page, "admin");
    await at(page, "Admin");
    assert.equal(await page.locator(".adminpage-side a:visible").count(), TOPICS.length);
    for (const t of TOPICS) {
      await link(page, t.title).click();
      await at(page, t.title);
      await sleep(150);
      const wide = await page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });
      assert.equal(wide, 0, t.title + " fits");
      await page.locator(".adminpage-up").click();
      await at(page, "Admin");
    }
    await page.setViewportSize({ width: 1100, height: 800 });
    await at(page, "Invites and links");
    await page.setViewportSize({ width: 390, height: 844 });
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
  },
  "a tapped banner": async () => {
    const who = await person(), { page } = who;
    await tap(who, { report: true, title: "New report" });
    await at(page, "Reports");
    await tap(who, { joinreq: true });
    await at(page, "Invites and links");
    await tap(who, { changelog: true, note: "latest" });
    await closed(page);
    assert.equal(await tap(who, { report: true }, true), "/#admin/reports");
    assert.equal(await tap(who, { joinreq: true }, true), "/#admin/invites");
    await who.load("#admin/reports");
    await at(page, "Reports");
  },
  "going to a chat leaves Admin": async () => {
    const { page, thread } = await person({ at: "#admin" });
    await at(page, "Invites and links");
    await page.evaluate(async (id) => (await import("/static/shellverbs.js")).verbs.openThreadById(id), thread);
    await closed(page);
    assert.equal(await hash(page), "");
  },
  "a new report shows by itself, but not over a half-written warning": async () => {
    const about = await member({ role: "member" }), who = await person({ knows: [about], at: "#admin/reports" }), { page } = who;
    await at(page, "Reports");
    await report(who, "the first one", { about });
    await until("it's there", () => page.getByText("the first one").isVisible());
    // The other cases' reports are listed here too.
    await page.locator(".adminpage .admin-report", { hasText: "the first one" }).locator("button", { hasText: "Warn…" }).click();
    await page.locator(".admin-report-detail textarea").fill("Please stop.");
    await report(who, "the second one");
    await sleep(1200);
    assert.equal(await page.locator(".admin-report-detail textarea").inputValue(), "Please stop.");
    await page.locator(".adminpage button", { hasText: "Send warning" }).click();
    await until("now the second", () => page.getByText("the second one").isVisible());
  },
  "no longer an admin": async () => {
    const boss = await member(), who = await person({ at: "#admin/reports" }), { page } = who;
    const role = (r) => post(`/api/admin/users/${who.id}/role`, { role: r }, boss.token);
    await at(page, "Reports");
    await report(who, "something private");
    await until("it's there", () => page.getByText("something private").isVisible());
    assert.equal((await role("member")).changed, true);
    await until("told", () => page.locator(".adminpage").innerText(), (t) => t === GONE + "\nBack to chats" || t === GONE + "\n\nBack to chats");
    assert.equal(await page.evaluate(() => document.body.textContent.includes("something private")), false);
    assert.equal(await focused(page), GONE);
    // Asked back while it's still on screen.
    await role("admin");
    await at(page, "Reports");
    await role("member");
    await until("told again", () => page.getByText(GONE).isVisible());
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
    await who.load("#admin/reports");
    await sleep(800);
    assert.equal(await page.locator(".adminpage").count(), 0, "nothing to open now");
    assert.equal(await hash(page), "");
  },
  "no longer an admin, with Admin's own chat open": async () => {
    const boss = await member(), who = await person(), { page } = who;
    const role = (r) => post(`/api/admin/users/${who.id}/role`, { role: r }, boss.token);
    await report(who, "something private");
    await page.evaluate(async () => { const { verbs } = await import("/static/shellverbs.js"); await verbs.openThread(await verbs.resolveAppThread("admin")); });
    await until("it's there", () => page.getByText("something private").isVisible());
    await role("member");
    await until("told", () => page.locator("#interface-pane").getByText(GONE).isVisible());
    assert.equal(await page.evaluate(() => document.body.textContent.includes("something private")), false);
    await role("admin");
    await until("back", () => page.getByText("something private").isVisible());
  },
  "no longer an admin, and heard only on reconnecting": async () => {
    const who = await person({ at: "#admin/reports" }), { page } = who;
    await at(page, "Reports");
    sql(`UPDATE users SET role='member' WHERE id='${who.id}'`); // no frame
    await page.evaluate(async () => (await import("/static/shellstate.js")).ws.close());
    await until("told", () => page.getByText(GONE).isVisible());
  },
  "signed out by the space": async () => {
    const boss = await member(), who = await person({ at: "#admin/reports" }), { page } = who;
    await at(page, "Reports");
    await post(`/api/admin/users/${who.id}/remove`, { member: true }, boss.token);
    await closed(page);
    await until("the line", () => page.locator("#app-pane").getByText("This space has signed you out").isVisible());
  },
  "someone who isn't an admin": async () => {
    const { page } = await person({ role: "member", at: "#admin/reports" });
    await sleep(800);
    assert.equal(await page.locator(".adminpage").count(), 0);
    assert.equal(await hash(page), "");
    await ask(page, "/admin");
    await until("the answer", () => page.getByText("Only this space's admins can open the admin panel.").isVisible());
  },
  "it couldn't be loaded": async () => {
    // The page itself, then one of the files it's made of.
    for (const file of ["adminpage", "adminpanel-reports"]) {
      const { page } = await person({ serviceWorkers: "block" });
      await until("the loading cover to go", () => page.locator("#app-loading").count(), (n) => n === 0);
      await page.locator(".composer .composer-input").click();
      await page.keyboard.type("half written");
      await page.route(`**/${file}.js`, (r) => r.abort());
      await palette(page, "admin");
      await until("told", () => page.getByText("This page couldn’t be loaded.").isVisible());
      await page.getByRole("button", { name: "Try again" }).click(); // still no answer
      await sleep(500);
      assert.equal(await page.getByText("This page couldn’t be loaded.").isVisible(), true);
      await page.unroute(`**/${file}.js`);
      await page.getByRole("button", { name: "Try again" }).click();
      await at(page, "Invites and links");
      await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
      await closed(page);
      assert.equal((await page.locator(".composer .composer-input").innerText()).trim(), "half written");
    }
  },
  "inside the iPhone and Mac apps, it's still the panel": async () => {
    const who = await person(), { page } = who;
    const embed = await page.evaluate(async () => {
      const { verbs } = await import("/static/shellverbs.js"), s = await import("/static/shellstate.js");
      const threadId = await verbs.resolveAppThread("admin");
      return { token: s.session.token, name: "Sam", threadId, threadKey: s.threadKeyB64[threadId], myUserId: s.myUserId, instanceKey: s.instanceKeyB64, view: "interface" };
    });
    const inApp = await who.ctx.newPage(), said = [];
    await inApp.exposeFunction("__said", (m) => said.push(m));
    await inApp.addInitScript((e) => {
      window.__lchatEmbed = e;
      window.webkit = { messageHandlers: new Proxy({}, { get: () => ({ postMessage: (m) => window.__said(JSON.stringify(m)) }) }) };
    }, embed);
    await inApp.goto(SPACE + "/#admin/reports");
    await until("the panel", () => inApp.locator(".admin-group:visible").count(), (n) => n === 11);
    await sleep(800);
    const already = await inApp.locator(".admin-report:visible").count(); // the other cases'
    await report(who, "sealed to a key this page never has");
    await until("a new report", () => inApp.locator(".admin-report:visible").count(), (n) => n > already);
    await inApp.evaluate(async () => (await import("/static/apps.js")).setupBridge().openAdmin());
    await sleep(500);
    assert.equal(await inApp.locator(".adminpage").count(), 0);
    await post(`/api/admin/users/${who.id}/role`, { role: "member" }, (await member()).token);
    await until("told", () => inApp.getByText(GONE).isVisible());
  },
};

// pictures: every topic in a wide window, and on a phone the list as well.
async function pictures(folder) {
  const finn = await member({ role: "member" }), dara = await member({ role: "member" });
  const aoife = await member({ knows: [finn, dara] });
  const host = await browse(aoife, { name: "Aoife" });
  await host.page.evaluate(async () => (await import("/static/apps.js")).setupBridge().saveSpace({ name: "Harbour Choir", email: "hello@harbourchoir.example", description: "Tuesdays at 7. New voices always welcome." }));
  // Each opens Eleven once, so their name is there to read.
  const named = async (who, name) => {
    const p = await browse(who, { name });
    await until(name + "'s name", () => host.page.evaluate(async (id) => (await import("/static/shellstate.js")).roster.find((e) => e.user_id === id)?.label, who.id), (l) => l === name);
    await p.ctx.close();
  };
  await Promise.all([named(finn, "Finn"), named(dara, "Dara")]);
  for (const role of ["admin", "member"]) await post(`/api/admin/users/${dara.id}/role`, { role }, aoife.token);
  await report(aoife, "Third time this week.", { from: dara, about: finn });
  const looks = ["light", "dark"].flatMap((colorScheme) => [["wide", { width: 1280, height: 860 }], ["phone", { width: 390, height: 844 }]].map(([kind, size]) => [kind, size, colorScheme]));
  await Promise.all(looks.map(async ([kind, size, colorScheme]) => {
    const { page, load } = await browse(aoife, { name: "Aoife", size, colorScheme, deviceScaleFactor: 2 });
    for (const t of [...(kind === "phone" ? [{ id: "", title: "Admin" }] : []), ...TOPICS]) {
      await load("#admin/" + t.id);
      await at(page, t.title);
      await sleep(900);
      await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-${t.id || "list"}.png` });
    }
  }));
  // And what's left of it for somebody who has just stopped being an admin.
  await post(`/api/admin/users/${dara.id}/role`, { role: "admin" }, aoife.token);
  const { page } = await browse(dara, { name: "Dara", at: "#admin/reports", size: { width: 1280, height: 860 }, deviceScaleFactor: 2 });
  await at(page, "Reports");
  await post(`/api/admin/users/${dara.id}/role`, { role: "member" }, aoife.token);
  await until("told", () => page.getByText(GONE).isVisible());
  await until("the loading cover to go", () => page.locator("#app-loading").count(), (n) => n === 0);
  await page.screenshot({ path: `${folder}/gone.png` });
}

const browser = await engine.launch({ executablePath: (ENGINE === "chromium" && process.env.LCHAT_CHROMIUM) || undefined });
let failed = 0;
try {
  await until("the space", async () => (await fetch(SPACE + "/api/version")).ok);
  sql("INSERT INTO config(key,value) VALUES('setup_complete','1') ON CONFLICT(key) DO UPDATE SET value='1'"); // no conversation about setting up
  if (process.env.LCHAT_SHOTS) await pictures(process.env.LCHAT_SHOTS);
  else {
    if (ENGINE !== "chromium") delete cases["a tapped banner"]; // no reaching into the service worker
    const waiting = Object.entries(cases).filter(([name]) => name.includes(process.env.ONLY || ""));
    const worker = async () => {
      for (let next; (next = waiting.shift());) {
        const [name, run] = next;
        try { await run(); console.log("PASS  " + name); } catch (e) { failed++; console.log("FAIL  " + name + "\n      " + e.message); }
      }
    };
    await Promise.all([worker(), worker(), worker()]);
  }
} finally {
  await browser.close();
  await space.close();
}
process.exit(failed ? 1 : 0);
