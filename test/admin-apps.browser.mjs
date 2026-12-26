// 🤖 Admin's Apps and bots in a real browser and against a real space.
//
//   go build -o /tmp/lchat ./cmd/lchat && node test/admin-apps.browser.mjs /tmp/lchat
//
// admin-page.browser.mjs says how to use other browsers and take pictures.
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import * as C from "../web/static/crypto.js";
import { parseInviteLink } from "../web/static/invite.js";

// One app is in the server's own folder, which is read from the environment.
const folder = mkdtempSync(path.join(tmpdir(), "eleven-apps-"));
process.on("exit", () => rmSync(folder, { recursive: true, force: true }));
writeFileSync(path.join(folder, "from-the-server.js"), "export const app = {};\n");
process.env.LCHAT_APPS_DIR = folder;
const { ADMIN, at, closed, ENGINE, focused, hash, link, member, person, post, run, SPACE, sql, until } = await import("./adminbrowser.mjs");

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const field = (page, words) => page.locator(".adminpage-main :is(input, textarea, select):visible").and(page.getByLabel(words, { exact: true }));
const list = (page, key) => page.locator(`.adminpage-main select[data-key="${key}"]:visible`);
const toggle = (page, key) => page.locator(`.adminpage-main input[data-key="${key}"]`);
const text = (page) => page.locator(".adminpage-main").innerText();
const says = (page, words) => until("it says " + words, () => text(page), (t) => t.includes(words));
const db = (q) => String(sql(q)).trim();
const config = (key) => db(`SELECT value FROM config WHERE key='${key}'`);
const wide = (page) => page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });
const opened = (to = "", opts) => person({ at: "#admin/apps" + to, serviceWorkers: "block", ...opts });
const choose = async (page, name, source) => {
  // Playwright's Firefox says the chooser was cancelled before it gives the
  // file, which no real one does.
  if (ENGINE === "firefox") await page.evaluate(() => Object.defineProperty(HTMLInputElement.prototype, "oncancel", { configurable: true, set() {} }));
  const [chooser] = await Promise.all([page.waitForEvent("filechooser"), button(page, "Install from a file…").click()]);
  await chooser.setFiles({ name, mimeType: "text/javascript", buffer: Buffer.from(source) });
};

// bot: one that's here, or that hasn't used its link.
async function bot(called, { waiting, kind = "bot", ...config } = {}) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  // Refused while another case has Bots turned off.
  const { user_id } = await until("the bot was added", () => post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash, label: called, agent: true, ...config }, ADMIN), (r) => r.user_id);
  if (!waiting) await use(inv);
  sql(`UPDATE bot_configs SET kind='${kind}' WHERE user_id='${user_id}'`);
  return user_id;
}
// use: what a bot does with its link the first time it runs.
async function use(inv) {
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  if (token) await post("/api/pubkey", { token, public_key: (await C.generateUserKeypair()).publicKey });
  return !!token;
}
const told = (id, what) => db(`SELECT ${what} FROM bot_configs WHERE user_id='${id}'`);

// The cases share one space, and those that change its settings take turns.
let turn = Promise.resolve();
const alone = (f) => () => (turn = turn.catch(() => {}).then(f));

const cases = {
  "what the space allows": alone(async () => {
    const { page, load } = await opened();
    await at(page, "Apps and bots");
    for (const [key, setting] of [["appsEnabled", "apps_enabled"], ["memberAppsEnabled", "member_apps_enabled"], ["aiEnabled", "ai_enabled"]]) {
      await until("on", () => toggle(page, key).isChecked());
      await toggle(page, key).press("Space");
      await until(setting + " off", () => config(setting), (v) => v === "0");
      await until("and shown", () => toggle(page, key).isChecked(), (on) => !on);
      assert.equal(await page.evaluate(() => document.activeElement.dataset.key), key, "it still has the focus");
    }
    await says(page, "Bots will only answer commands.");
    await list(page, "who").selectOption({ label: "Only admins" });
    await until("saved", () => config("space_installs_admins"), (v) => v === "1");
    await load("#admin/apps");
    await until("off", () => toggle(page, "aiEnabled").isChecked(), (on) => !on);
    assert.equal(await list(page, "who").inputValue(), "admins");
    // Refused, it goes back to how it was.
    await page.route("**/api/admin/settings", (r) => r.abort());
    await toggle(page, "aiEnabled").press("Space");
    await says(page, "That couldn’t be changed. Try again.");
    assert.equal(await toggle(page, "aiEnabled").isChecked(), false);
    await list(page, "who").selectOption({ label: "Anyone" });
    await until("back", () => list(page, "who").inputValue(), (v) => v === "admins");
    await page.unroute("**/api/admin/settings");
    for (const key of ["aiEnabled", "appsEnabled", "memberAppsEnabled"]) await toggle(page, key).press("Space");
    await list(page, "who").selectOption({ label: "Anyone" });
    await until("all on", () => ["ai_enabled", "apps_enabled", "member_apps_enabled", "space_installs_admins"].map(config).join(), (v) => v === "1,1,1,0");
  }),
  "what a bot is told never comes, and then it does": async () => {
    const slow = await bot("Slow", { listen: "name" }), told = "This page couldn’t be loaded. Check your connection and try again.";
    for (const press of [false, true]) {
      const { page } = await opened("", { serviceWorkers: "block" }), held = [];
      const line = page.locator(".adminpage-main p:visible", { hasText: told }), again = page.locator(".adminpage-main button:visible", { hasText: "Try again" });
      await page.route("**/config", (r) => { held.push(r); });
      await page.evaluate((to) => { location.hash = to; }, "#admin/apps/bot-" + slow);
      await line.waitFor({ timeout: 40_000 });
      if (press) {
        await again.click();
        await until("asked again", () => held.length, (n) => n === 2);
      }
      await held[0].continue();
      await until("filled in", () => list(page, "adminbot-groups").inputValue(), (v) => v === "name");
      assert.deepEqual([await line.count(), await again.count()], [0, 0]);
    }
  },
  "the bots, and what each is told": async () => {
    const [sunny, moon] = [await bot("Sunny", { listen: "name" }), await bot("Moon")], hooks = await bot("Hooks", { kind: "webhook" });
    const later = await bot("Later", { waiting: true });
    const { page } = await opened();
    await row(page, "Bots").last().click();
    await at(page, "Bots");
    await until("Sunny", () => row(page, "Sunny").innerText().catch(() => ""), (t) => t.includes("Also answers to its name"));
    await until("Moon", () => row(page, "Moon").innerText(), (t) => t.includes("Answers when it’s mentioned"));
    assert.match(await row(page, "Later").innerText(), /^Later\s+Invited (today|yesterday)\. Hasn’t joined yet\.$/);
    assert.equal(await row(page, "Hooks").count(), 0, "a webhook isn't a bot here");
    await row(page, "Later").click();
    await at(page, "Later");
    await until("its own page says so too", () => page.locator(".adminpage-main").innerText(), (t) => /Invited (today|yesterday)\. Hasn’t joined yet\./.test(t));
    await page.goBack();
    await at(page, "Bots");
    await row(page, "Sunny").click();
    await at(page, "Sunny");
    assert.equal(await hash(page), "#admin/apps/bot-" + sunny);
    await until("filled in", () => list(page, "adminbot-groups").inputValue(), (v) => v === "name");
    // Only what was changed is saved: another admin may be at it too.
    await field(page, "How it should behave").fill("Be brief.");
    await field(page, "What it does").fill("Finds the sheet music");
    sql(`UPDATE bot_configs SET docs='Rehearsals are on Tuesdays.', welcome='Hello' WHERE user_id='${sunny}'`);
    await button(page, "Save").click();
    await says(page, "Saved.");
    assert.equal(told(sunny, "system_prompt||'|'||docs||'|'||listen||'|'||description||'|'||welcome"), "Be brief.|Rehearsals are on Tuesdays.|name|Finds the sheet music|Hello");
    assert.equal(await focused(page), "Save");
    await page.route("**/config", (r) => (r.request().method() === "POST" ? r.abort() : r.continue()));
    await list(page, "adminbot-groups").selectOption({ label: "Answers when it’s mentioned" });
    await button(page, "Save").click();
    await says(page, "That couldn’t be changed. Try again.");
    assert.equal(await list(page, "adminbot-groups").inputValue(), "", "what was chosen is still there");
    await page.unroute("**/config");
    await button(page, "Save").click();
    await until("saved", () => told(sunny, "listen"), (v) => v === "");
    // Half-written, it's still there after a look at another page. With nothing
    // half-written, it's read again.
    await field(page, "How it should behave").fill("Be brief, and");
    await page.locator(".adminpage-up").click();
    await at(page, "Bots");
    await row(page, "Moon").click();
    await at(page, "Moon");
    await until("Moon's own", () => field(page, "How it should behave").inputValue(), (v) => v === "");
    await page.goBack();
    await at(page, "Bots");
    await row(page, "Sunny").click();
    await at(page, "Sunny");
    await until("read again", () => field(page, "How it should behave").inputValue(), (v) => v === "Be brief.");
    await field(page, "How it should behave").fill("Be brief, and");
    await page.locator(".adminpage-up").click();
    await at(page, "Bots");
    sql(`UPDATE bot_configs SET docs='Rehearsals have moved.' WHERE user_id='${sunny}'`);
    await row(page, "Sunny").click();
    await at(page, "Sunny");
    assert.equal(await field(page, "How it should behave").inputValue(), "Be brief, and");
    await button(page, "Save").click();
    await says(page, "Saved.");
    assert.equal(told(sunny, "system_prompt||'|'||docs"), "Be brief, and|Rehearsals have moved.");
    await page.locator(".adminpage-up").click();
    await at(page, "Bots");
    await row(page, "Sunny").click();
    await until("read again", () => field(page, "What it should always know").inputValue(), (v) => v === "Rehearsals have moved.");
    await page.locator(".adminpage-up").click();
    await at(page, "Bots");
    await until("the list knows", () => row(page, "Sunny").innerText(), (t) => t.includes("Answers when it’s mentioned"));
    // Somebody else removes it: this page has nothing to show.
    await row(page, "Moon").click();
    await at(page, "Moon");
    await post(`/api/admin/users/${moon}/remove`, {}, ADMIN);
    await page.reload();
    await at(page, "Bots");
    assert.ok(hooks && later);
  },
  "adding one, giving it its link, and removing it": alone(async () => {
    const { page, load } = await opened("/bots");
    await at(page, "Bots");
    await row(page, "Add a bot…").click();
    await at(page, "Add a bot");
    await button(page, "Add this bot").click();
    await says(page, "Give the bot a name first.");
    assert.equal(await page.evaluate(() => document.activeElement.id), "adminbot-name");
    await field(page, "Name").fill("Librarian");
    await field(page, "How it should behave").fill("Be kind.");
    // Half-written, and kept.
    await link(page, "Server").click();
    await at(page, "Server");
    await page.goBack();
    await at(page, "Add a bot");
    assert.equal(await field(page, "Name").inputValue(), "Librarian");
    await page.route("**/api/admin/key-invites", (r) => r.abort());
    await button(page, "Add this bot").click();
    await says(page, "The bot couldn’t be added. Try again.");
    await page.unroute("**/api/admin/key-invites");
    await button(page, "Add this bot").click();
    await at(page, "Librarian");
    const id = (await hash(page)).slice("#admin/apps/bot-".length);
    assert.equal(told(id, "system_prompt||'|'||available_to_members"), "Be kind.|1");
    assert.equal(db("SELECT count(*) FROM users WHERE label='Librarian'"), "1");
    // The link is what a bot is given, and it's only shown here.
    await says(page, "It works once, and won’t be shown again.");
    const first = await field(page, "Link for Librarian").inputValue();
    assert.ok(first.startsWith(SPACE + "/join/"), first);
    await page.locator(".adminpage-up").click();
    await at(page, "Bots");
    await row(page, "Librarian").click();
    await at(page, "Librarian");
    assert.equal(await field(page, "Link for Librarian").count(), 0);
    await button(page, "Make a new link").click();
    const second = await until("another", () => field(page, "Link for Librarian").inputValue());
    assert.notEqual(second, first);
    const invOf = async (l) => C.deriveInvite(new URL(l).hash.slice(1).split("~")[0].replace(/^e1\./, ""));
    assert.ok(parseInviteLink(second));
    assert.equal(await use(await invOf(second)), true);
    assert.equal(db(`SELECT count(*) FROM device_tokens WHERE user_id='${id}'`), "1", "it's that bot, not another");
    await load("#admin/apps/bot-" + id);
    await at(page, "Librarian");
    await until("no more links", () => button(page, "Make a new link").count(), (n) => n === 0);
    await button(page, "Remove this bot").click();
    await until("the question", () => focused(page), (t) => t.startsWith("Remove Librarian?"));
    await button(page, "Cancel").click();
    await page.route(`**/api/admin/users/${id}/remove`, (r) => r.abort());
    await button(page, "Remove this bot").click();
    await button(page, "Remove this bot").click();
    await says(page, "That couldn’t be changed. Try again.");
    await page.unroute(`**/api/admin/users/${id}/remove`);
    await button(page, "Remove this bot").click();
    await button(page, "Remove this bot").click();
    await at(page, "Bots");
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${id}'`), "0");
    assert.equal(await row(page, "Librarian").count(), 0);
  }),
  "a new bot's link outlasts a read that failed": alone(async () => {
    const { page } = await opened("/new");
    await at(page, "Add a bot");
    await field(page, "Name").fill("Archivist");
    await page.route("**/api/admin/users", (r) => r.abort());
    await button(page, "Add this bot").click();
    await at(page, "Bots");
    assert.equal(await row(page, "Archivist").count(), 0, "not heard of yet");
    await page.unroute("**/api/admin/users");
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
    await row(page, "Archivist").click();
    await at(page, "Archivist");
    const l = await until("its link", () => field(page, "Link for Archivist").inputValue());
    assert.ok(parseInviteLink(l));
    await page.locator(".adminpage-up").click();
    await at(page, "Bots");
    await row(page, "Archivist").click();
    await at(page, "Archivist");
    assert.equal(await field(page, "Link for Archivist").count(), 0, "once");
  }),
  "no bots can be added while Bots is off": alone(async () => {
    const { page, load } = await opened();
    await until("on", () => toggle(page, "botsEnabled").isChecked());
    await toggle(page, "botsEnabled").press("Space");
    await until("off", () => config("bots_enabled"), (v) => v === "0");
    for (const to of ["bots", "new"]) {
      await load("#admin/apps/" + to);
      await says(page, "To add a bot, turn on Bots in Apps and bots first.");
      assert.equal(await row(page, "Add a bot…").count() + await button(page, "Add this bot").count(), 0);
    }
    await load("#admin/apps");
    await until("off", () => toggle(page, "botsEnabled").isChecked(), (on) => !on);
    await toggle(page, "botsEnabled").press("Space");
    await until("on", () => config("bots_enabled"), (v) => v === "1");
  }),
  "installing an app from a file, and deleting it": async () => {
    const { page, load } = await opened("/installed");
    await at(page, "Installed apps");
    await says(page, "Only install one you trust.");
    await choose(page, "Seating plan.js", "export const a = 1;");
    await says(page, "App names are lowercase letters, digits, and dashes only.");
    await choose(page, "seating.js", "  \n");
    await says(page, "The app source is empty.");
    await page.route("**/api/admin/apps/seating", (r) => r.abort());
    await choose(page, "seating.js", "export const a = 1;");
    await says(page, "Couldn't install that app.");
    await page.unroute("**/api/admin/apps/seating");
    await choose(page, "Seating.js", "export const a = 1;");
    await at(page, "seating");
    await says(page, "Installed seating. People will have it the next time they open Eleven or reload the page.");
    await says(page, "Version 1");
    assert.equal(db("SELECT source FROM custom_apps WHERE name='seating'"), "export const a = 1;");
    assert.equal(await (await fetch(SPACE + await row(page, "View source").getAttribute("href"))).text(), "export const a = 1;");
    await page.locator(".adminpage-up").click();
    await at(page, "Installed apps");
    await choose(page, "seating.js", "export const a = 2;"); // the same name replaces it
    await at(page, "seating");
    await says(page, "Version 2");
    await load("#admin/apps/app-seating");
    await at(page, "seating");
    assert.ok(!(await text(page)).includes("Installed seating"), "said once");
    await button(page, "Delete this app").click();
    await until("the question", () => focused(page), (t) => t === "Delete the app “seating” for everyone?");
    await page.keyboard.press("Escape");
    assert.equal(await page.locator(".adminpage").count(), 1);
    await page.route("**/api/admin/apps/seating", (r) => r.abort());
    await button(page, "Delete this app").click();
    await button(page, "Delete this app").click();
    await says(page, "Couldn't delete that app.");
    await page.unroute("**/api/admin/apps/seating");
    await button(page, "Delete this app").click();
    await button(page, "Delete this app").click();
    await at(page, "Installed apps");
    assert.equal(await row(page, "seating").count(), 0);
    assert.equal(db("SELECT count(*) FROM custom_apps WHERE name='seating'"), "0");
    // One in the server's folder can be read here, and not deleted.
    await row(page, "from-the-server").click();
    await at(page, "from-the-server");
    await says(page, "so it can only be deleted there.");
    assert.equal(await button(page, "Delete this app").count(), 0);
  },
  "pasting the code": async () => {
    const { page } = await opened("/installed");
    await row(page, "Paste the code…").click();
    await at(page, "Paste the code");
    await field(page, "Name").fill("Tea Rota");
    await field(page, "Code").fill("export const tea = 1;");
    await button(page, "Install").click();
    await says(page, "App names are lowercase letters, digits, and dashes only.");
    assert.equal(await page.evaluate(() => document.activeElement.id), "adminapp-name");
    await field(page, "Name").fill("tea-rota");
    await page.locator(".adminpage-up").click();
    await at(page, "Installed apps");
    await page.goBack();
    await at(page, "Paste the code");
    assert.equal(await field(page, "Code").inputValue(), "export const tea = 1;");
    await button(page, "Install").click();
    await at(page, "tea-rota");
    assert.equal(db("SELECT source FROM custom_apps WHERE name='tea-rota'"), "export const tea = 1;");
    await page.locator(".adminpage-up").click();
    await row(page, "Paste the code…").click();
    assert.equal(await field(page, "Code").inputValue(), "", "it's been installed");
  },
  "incoming webhooks": async () => {
    const { page } = await opened();
    await row(page, "Incoming webhooks").click();
    await closed(page);
    await until("its own page", () => page.locator("body").innerText(), (t) => /webhook/i.test(t));
  },
  "when something can't be read": async () => {
    const id = await bot("Quiet");
    const { page, load } = await opened("", { size: { width: 1200, height: 800 } });
    let broken = true;
    await page.route("**/api/admin/apps", (r) => (broken ? r.abort() : r.continue()));
    await page.route("**/config", (r) => (broken ? r.abort() : r.continue()));
    await load("#admin/apps/installed");
    await says(page, "This page couldn’t be loaded. Check your connection and try again.");
    await load("#admin/apps/bot-" + id);
    await says(page, "This page couldn’t be loaded. Check your connection and try again.");
    assert.equal(await button(page, "Save").count(), 0, "nothing to save over what it's told");
    broken = false;
    await button(page, "Try again").click();
    await until("there", () => field(page, "What it does").count(), (n) => n === 1);
    await load("#admin/apps/bot-nobody");
    await at(page, "Bots");
    await load("#admin/apps/app-nothing");
    await at(page, "Installed apps");
  },
  "on a phone": async () => {
    const long = "Fionnuala the Librarian of the Lower Harbour Choir and Orchestra", id = await bot(long, { waiting: true });
    const { page, load } = await opened("", { size: { width: 390, height: 844 } });
    for (const [to, title] of [["", "Apps and bots"], ["/bots", "Bots"], ["/new", "Add a bot"], ["/bot-" + id, long], ["/installed", "Installed apps"], ["/paste", "Paste the code"], ["/app-from-the-server", "from-the-server"]]) {
      await load("#admin/apps" + to);
      await at(page, title);
      assert.equal(await wide(page), 0, title + " fits");
    }
  },
};

const pictures = async (dir) => {
  const sunny = await bot("Sunny", { description: "Finds the sheet music", system_prompt: "Be brief, and kind.", docs: "Rehearsals are on Tuesdays at 7.", listen: "name", available_to_members: true }), later = await bot("Librarian", { waiting: true });
  await fetch(SPACE + "/api/admin/apps/seating-plan", { method: "PUT", headers: { "Content-Type": "application/json", Authorization: "Bearer " + ADMIN }, body: JSON.stringify({ source: "export const a = 1;" }) });
  for (const [size, w] of [["wide", { width: 1200, height: 900 }], ["phone", { width: 390, height: 844 }]]) for (const colorScheme of ["light", "dark"]) {
    const { page, load } = await opened("", { size: w, colorScheme });
    for (const [to, title, called] of [["", "Apps and bots", "apps"], ["/bots", "Bots", "bots"], ["/new", "Add a bot", "new"], ["/bot-" + sunny, "Sunny", "bot"], ["/bot-" + later, "Librarian", "waiting"], ["/installed", "Installed apps", "installed"], ["/paste", "Paste the code", "paste"], ["/app-seating-plan", "seating-plan", "app"]]) {
      await load("#admin/apps" + to);
      await at(page, title);
      if (called === "waiting") { await button(page, "Make a new link").click(); await field(page, "Link for Librarian").waitFor(); }
      if (called === "app") await button(page, "Delete this app").click();
      await page.waitForTimeout(500);
      await page.screenshot({ path: path.join(dir, `${called}-${size}-${colorScheme}.png`) });
    }
  }
};
await run(cases, pictures);
