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
import { createServer } from "node:http";
import { TOPICS, GONE } from "../web/static/admintopics.js";
import { ADMIN, ENGINE, SPACE, ask, at, browse, closed, embedded, focused, hash, link, member, name, palette, person, post, report, run, sleep, sql, until } from "./adminbrowser.mjs";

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

const openChat = (page) => page.evaluate(async () => { const { verbs } = await import("/static/shellverbs.js"); await verbs.openThread(await verbs.resolveAppThread("admin")); });

const cases = {
  "every way in": async () => {
    const { page, errors } = await person();
    await ask(page, "/admin");
    await at(page, "Overview");
    assert.equal(await hash(page), "#admin");
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
    assert.equal(await hash(page), "");
    await palette(page, "admin");
    await at(page, "Overview");
    await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
    await closed(page);
    await page.locator("#new-chat").click();
    await page.locator(".list-row", { hasText: /^\W*Admin$/ }).click();
    await at(page, "Overview");
    assert.equal(await page.locator(".overlay").count(), 0);
    await until("Admin's chat, for its dot", () => page.locator("#thread-list").getByText("Admin", { exact: true }).count());
    assert.deepEqual(errors, []);
  },
  "/admin in the address bar": async () => {
    const { page } = await person();
    await page.goto(SPACE + "/admin");
    await at(page, "Overview");
    await page.goto(SPACE + "/admin#token=" + ADMIN);
    await until("the old page", () => page.locator("#console").isVisible());
    const other = await person({ role: "member" });
    await other.page.goto(SPACE + "/admin");
    await until("the old words", () => other.page.locator("#locked").isVisible());
  },
  "every topic has a page of its own": async () => {
    const { page, errors, load } = await person(), panel = [];
    page.on("request", (r) => /\/adminpanel(-\w+)?\.js/.test(r.url()) && panel.push(r.url()));
    await load("#admin");
    await at(page, "Overview");
    for (const t of TOPICS) {
      await link(page, t.title).click();
      await at(page, t.title);
      await until("something to use", () => page.locator(".adminpage-main :is(a.adminrow, button, input, select):visible").count());
    }
    assert.equal(await page.locator(".adminpage .admin-group").count(), 0, "none of it is the apps' panel");
    assert.deepEqual(panel, [], "whose files aren't fetched");
    assert.deepEqual(errors, []);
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
    await at(page, "Overview");
    await load("");
    await palette(page, "admin");
    await at(page, "Overview");
    await page.goBack();
    await closed(page);
  },
  "the keyboard, and what's behind": async () => {
    const { page } = await person();
    await page.locator(".composer .composer-input").click();
    await until("the loading cover to go", () => page.locator("#app-loading").count(), (n) => n === 0);
    await palette(page, "admin");
    await at(page, "Overview");
    assert.equal(await focused(page), "Overview");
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
    assert.equal(await page.locator(".adminpage a[aria-current=page]").getAttribute("data-topic"), "reports");
    await page.locator(".adminpage-chats").focus();
    await page.keyboard.press("Enter");
    await closed(page);
    assert.ok(await page.evaluate(() => !!document.activeElement.closest(".composer")), "back in the message box");
    assert.equal(await page.evaluate(() => document.querySelectorAll("[inert]").length), 0);
  },
  "a sheet or a dialog opens over it": async () => {
    const { page } = await person({ at: "#admin/invites" });
    await at(page, "Invites and links");
    const top = (sel) => page.evaluate((sel) => {
      const r = document.querySelector(sel).getBoundingClientRect(), hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
      return !hit.closest(".adminpage");
    }, sel);
    await page.locator(".adminpage button", { hasText: "Invite an admin…" }).click();
    await until("the invite", () => page.locator(".sheet h2", { hasText: "Admin invite" }).isVisible());
    assert.equal(await top(".overlay .sheet"), true, "in front of the page");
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
    assert.equal(await page.locator(".adminpage-side a[data-topic]:visible").count(), TOPICS.length - 1, "this is Overview");
    for (const t of TOPICS.slice(1)) {
      await link(page, t.title).click();
      await at(page, t.title);
      await sleep(150);
      const wide = await page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });
      assert.equal(wide, 0, t.title + " fits");
      await page.locator(".adminpage-up").click();
      await at(page, "Admin");
    }
    await page.setViewportSize({ width: 1100, height: 800 });
    await at(page, "Overview");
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
    await at(page, "Overview");
    await page.evaluate(async (id) => (await import("/static/shellverbs.js")).verbs.openThreadById(id), thread);
    await closed(page);
    assert.equal(await hash(page), "");
  },
  "no longer an admin": async () => {
    const boss = await member(), who = await person(), { page } = who;
    const role = (r) => post(`/api/admin/users/${who.id}/role`, { role: r }, boss.token);
    await who.load("#admin/reports/" + await report(who, "something private"));
    await until("it's there", () => page.getByText("something private").isVisible());
    assert.equal((await role("member")).changed, true);
    await until("told", () => page.locator(".adminpage").innerText(), (t) => t === GONE + "\nBack to chats" || t === GONE + "\n\nBack to chats");
    assert.equal(await page.evaluate(() => document.body.textContent.includes("something private")), false);
    assert.equal(await focused(page), GONE);
    // Asked back while it's still on screen.
    await role("admin");
    await until("it's back", () => page.getByText("something private").isVisible());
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
    const role = (r) => post(`/api/admin/users/${who.id}/role`, { role: r }, boss.token), settings = page.locator("#admin-settings");
    await openChat(page);
    await settings.waitFor();
    // A real report's line comes once for however many there are at once, and
    // another case may have just had it. Or it may land here as well: the last.
    await page.evaluate(async () => (await import("/static/apps.js")).emitAppEvent((await import("/static/shellstate.js")).activeId, { type: "admin.report", n: 1 }));
    const see = page.getByRole("button", { name: "See the report" }).last();
    await see.waitFor();
    await role("member");
    await until("no Settings", () => settings.count(), (n) => n === 0);
    await see.click();
    await until("told", () => page.locator(".chatapp-feed").getByText(GONE).isVisible());
    assert.equal(await page.locator(".adminpage").count(), 0);
    await role("admin");
    await settings.waitFor();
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
  "a read that never answers": async () => {
    const told = "This page couldn’t be loaded. Check your connection and try again.";
    // What's read, on which page of Admin, and something that's only there once it has been.
    await Promise.all([["users", "reports", "Closed"], ["tiers", "people", "Invite someone"], ["join-links", "invites", "New join link"], ["audit", "reports/log", ""]].map(async ([api, at, there]) => {
      const { page } = await person({ serviceWorkers: "block" }), it = page.locator(".adminpage-main p:visible", { hasText: told }), again = page.locator(".adminpage-main button:visible", { hasText: "Try again" });
      const drawn = () => (there ? page.locator(".adminpage-main").locator("button:visible, a:visible", { hasText: there }).first() : page.locator(".adminpage-main p:visible, .adminpage-main .adminrow:visible").filter({ hasText: /Nothing yet|admin|link|member/ }).first());
      const held = [];
      let holding = true;
      await page.route((u) => u.pathname.endsWith("/" + api), (r) => { if (holding) held.push(r); else r.continue(); });
      await page.evaluate((to) => { location.hash = "#admin/" + to; }, at);
      await it.waitFor({ timeout: 40_000 });
      assert.equal(await again.isEnabled(), true, api);
      // A late answer still counts, without anyone pressing.
      if (api === "users") {
        for (const r of held) await r.continue();
        await drawn().waitFor();
        assert.equal(await it.count(), 0);
        return;
      }
      holding = false;
      // Anything that changes in the space, by another case, reads it all again:
      // then the page is drawn already, and there's nothing to press.
      await again.click({ timeout: 5000 }).catch(async (e) => { if (await again.count()) throw e; });
      await drawn().waitFor();
      assert.equal(await it.count(), 0, api);
    }));
  },
  "Try again while the first read is still going": async () => {
    for (const first of ["the old answer comes first", "the new answer comes first"]) {
      const { page } = await person({ serviceWorkers: "block" }), held = [];
      const told = page.locator(".adminpage-main p:visible", { hasText: "This page couldn’t be loaded." });
      const drawn = page.locator(".adminpage-main a:visible", { hasText: "Old Name" }), now = page.locator(".adminpage-main a:visible", { hasText: "New Name" });
      const answer = (r, label) => r.fulfill({ json: { users: [{ id: "x", label, joined: true, role: "member" }] } });
      // Another case changing the space starts a read too, and Safari sends one
      // request for two alike: so only the first is counted on, and any others
      // are answered together.
      let go;
      const gone = new Promise((yes) => { go = yes; });
      await page.route("**/api/admin/users", (r) => { if (held.push(r) > 1) gone.then(() => answer(r, "New Name")); });
      await page.evaluate(() => { location.hash = "#admin/people"; });
      await told.waitFor({ timeout: 40_000 });
      await page.locator(".adminpage-main button:visible", { hasText: "Try again" }).click();
      await until("asked again", () => held.length, (n) => n > 1);
      if (first === "the old answer comes first") {
        await answer(held[0], "Old Name");
        await drawn.waitFor();
        assert.equal(await told.count(), 0, "drawn without waiting for the new one");
        go();
        await now.waitFor();
        assert.equal(await drawn.count(), 0);
      } else {
        go();
        await now.waitFor();
        await answer(held[0], "Old Name");
        await sleep(600);
        assert.equal(await now.count(), 1, "the old one doesn't replace it");
        assert.equal(await drawn.count(), 0);
      }
    }
  },
  "it couldn't be loaded": async () => {
    // The page itself, then one of the files it's made of.
    for (const file of ["adminpage", "adminlinkspage"]) {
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
      await at(page, "Overview");
      await page.locator(".adminpage button", { hasText: "Back to chats" }).click();
      await closed(page);
      assert.equal((await page.locator(".composer .composer-input").innerText()).trim(), "half written");
    }
  },
  "one of its files never comes, and then it does": async () => {
    const { page } = await person({ serviceWorkers: "block" });
    let held = 0, holding = true;
    await page.route("**/adminlinkspage.js", (r) => { if (holding) held++; else r.continue(); });
    const t = Date.now();
    await palette(page, "admin");
    await until("asked for", () => held, (n) => n === 1);
    await page.getByText("This page couldn’t be loaded.").waitFor({ timeout: 40_000 });
    assert.ok(Date.now() - t > 19_000, "it was given time");
    holding = false;
    await page.getByRole("button", { name: "Try again" }).click();
    await at(page, "Overview");
  },
  "the first try gives up after a second one opened it": async () => {
    const { page } = await person({ serviceWorkers: "block" });
    let held = 0;
    await page.route("**/adminlinkspage.js", (r) => { if (held++) r.continue(); });
    await palette(page, "admin");
    await until("asked for", () => held, (n) => n === 1);
    await page.evaluate(() => { location.hash = "#admin/people"; });
    await at(page, "People");
    await sleep(22_000);
    await at(page, "People");
    assert.equal(await page.locator(".adminpage-says").count(), 0, "it replaced a page that works");
  },
  "a slow connection that keeps going isn't cut off": async () => {
    // Four pieces, eight seconds apart, from a server of its own.
    const slow = createServer(async (q, r) => {
      const file = Buffer.from(await (await fetch(SPACE + q.url)).arrayBuffer()), part = Math.ceil(file.length / 4);
      r.writeHead(200, { "Content-Type": "text/javascript", "Access-Control-Allow-Origin": "*" });
      for (let i = 0; i < 4; i++) { r.write(file.subarray(i * part, (i + 1) * part)); await sleep(8000); }
      r.end();
    });
    await new Promise((done) => slow.listen(0, "127.0.0.1", done));
    const { page, load } = await person({ serviceWorkers: "block" });
    if (ENGINE === "webkit") {
      // Only here do the page's own rules (CSP) stop it fetching from there.
      await page.route(SPACE + "/", async (r) => {
        const res = await r.fetch(), { "content-security-policy": _, ...headers } = res.headers();
        await r.fulfill({ response: res, headers });
      });
      await load();
    }
    let first = true;
    await page.route("**/adminlinkspage.js", (r) => {
      if (!first) return r.continue();
      first = false;
      r.continue({ url: `http://127.0.0.1:${slow.address().port}${new URL(r.request().url()).pathname}` });
    });
    const t = Date.now();
    await palette(page, "admin");
    await page.locator(".adminpage-main h1").first().waitFor({ timeout: 60_000 });
    await at(page, "Overview");
    assert.ok(Date.now() - t > 30_000, "it really was slow");
    slow.close();
  },
  "inside the iPhone and Mac apps, it's still the panel": async () => {
    const who = await person();
    const inApp = await embedded(who, "#admin/reports");
    await until("the panel", () => inApp.locator(".admin-group:visible").count(), (n) => n === 11);
    await sleep(800);
    // All of it came: its own files, and the styles it shares with the page.
    const came = await inApp.evaluate(() => [...new Set(performance.getEntriesByType("resource").map((r) => r.name.match(/\/(adminpanel[\w-]*)\.js/)?.[1]).filter(Boolean))].sort());
    assert.deepEqual(came, ["adminpanel", "adminpanel-joinlinks", "adminpanel-levels", "adminpanel-reports", "adminpanelstyles"]);
    const look = (what, prop) => inApp.locator(what).first().evaluate((el, prop) => getComputedStyle(el)[prop], prop);
    assert.deepEqual([await look(".admin-switch", "width"), await look(".admin-switch .knob", "borderRadius"), await look(".admin-preview", "borderRadius"), await look(".admin-row", "display")], ["42px", "999px", "22px", "flex"]);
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
  await Promise.all([name(finn, "Finn"), name(dara, "Dara")]);
  for (const role of ["admin", "member"]) await post(`/api/admin/users/${dara.id}/role`, { role }, aoife.token);
  await report(aoife, "Third time this week.", { from: dara, about: finn });
  const looks = ["light", "dark"].flatMap((colorScheme) => [["wide", { width: 1280, height: 860 }], ["phone", { width: 390, height: 844 }]].map(([kind, size]) => [kind, size, colorScheme]));
  await Promise.all(looks.map(async ([kind, size, colorScheme]) => {
    const { page, load } = await browse(aoife, { name: "Aoife", size, colorScheme, deviceScaleFactor: 2 });
    for (const t of [...(kind === "phone" ? [{ id: "", title: "Admin" }] : []), ...TOPICS.slice(kind === "phone" ? 1 : 0)]) {
      await load("#admin/" + t.id);
      await at(page, t.title);
      await sleep(900);
      await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-${t.id || (kind === "phone" ? "list" : "overview")}.png` });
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

if (ENGINE !== "chromium") delete cases["a tapped banner"]; // no reaching into the service worker
await run(cases, pictures);
