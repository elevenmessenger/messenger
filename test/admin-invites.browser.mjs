// 🤖 admin-invites.browser.mjs: Admin's Invites and links in a real browser
// against a real space: asking to join, a page for each join link, a new one,
// and who can invite. Run it as admin-page.browser.mjs says, when those pages or
// what the server says about join links change.
import assert from "node:assert/strict";
import * as C from "../web/static/crypto.js";
import { SPACE, at, browse, focused, hash, link, member, name, person, post, run, sleep, sql, until } from "./adminbrowser.mjs";

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const list = (page, key) => page.locator(`.adminpage-main select[data-key="${key}"]:visible`);
const says = (page, words) => until("it says " + words, () => page.locator(".adminpage-main").innerText(), (t) => t.includes(words));
const db = (q) => String(sql(q)).trim();
const of = (id, what) => db(`SELECT ${what} FROM join_links WHERE id='${id}'`);
const wide = (page) => page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });

// linked: an admin, on the page of a join link of the case's own.
async function linked(label, policy = {}, opts = {}) {
  const who = await person({ name: "Aoife", serviceWorkers: "block", ...opts });
  who.link = (await post("/api/admin/join-links", { label, ...policy }, who.token)).id;
  await who.load("#admin/invites/" + who.link);
  await at(who.page, label);
  return who;
}
// knock: somebody asks to join with a link, their name sealed to these admins.
async function knock(id, called, note, admins) {
  const kp = await C.generateUserKeypair();
  const blobs = await Promise.all(admins.map(async (a) => ({ admin_id: a.id, blob: await C.sealForPub(a.kp.publicKey, { name: called, note }) })));
  return post(`/api/join-link/${id}/knock`, { public_key: kp.publicKey, blobs });
}

const cases = {
  "the list, a link's page, and back": async () => {
    const { page, link: id, errors } = await linked("Newsletter", { max_joins: 50 });
    await says(page, "0 of 50 joins used");
    await page.locator(".adminpage-up").click();
    await at(page, "Invites and links");
    assert.equal(await hash(page), "#admin/invites");
    assert.match(await row(page, "Newsletter").innerText(), /You let each person in\. 0 of 50 joins used/);
    await says(page, "One link for everyone, for a newsletter or a poster.");
    assert.equal(await button(page, "Invite someone").count(), 1);
    await row(page, "Newsletter").click();
    await at(page, "Newsletter");
    assert.equal(await focused(page), "Newsletter");
    assert.equal(await hash(page), "#admin/invites/" + id);
    assert.deepEqual(errors, []);
  },
  "copying it": async () => {
    const { page, link: id } = await linked("Poster");
    await page.evaluate(() => { Object.defineProperty(navigator, "clipboard", { value: { writeText: async (t) => { window.copied = t; } } }); });
    await button(page, "Copy link").click();
    await says(page, "Link copied.");
    assert.ok((await page.evaluate(() => window.copied)).startsWith(SPACE + "/ask#l=" + id));
    await page.evaluate(() => { navigator.clipboard.writeText = async () => { throw new Error("no"); }; });
    await button(page, "Copy link").click();
    await says(page, "Select the link and copy it.");
    assert.ok((await page.evaluate(() => String(getSelection()) || document.activeElement.value)).includes("#l=" + id));
  },
  "how many, and until when": async () => {
    const { page, link: id, load } = await linked("Fair", { max_joins: 25 });
    assert.deepEqual(await list(page, "many").locator("option").allInnerTexts(), ["Up to 10", "Up to 25", "Up to 50", "Up to 100", "No limit"]);
    assert.equal(await list(page, "many").inputValue(), "25");
    await list(page, "many").selectOption({ label: "Up to 100" });
    await until("saved", () => of(id, "max_joins"), (n) => n === "100");
    await says(page, "0 of 100 joins used");
    await list(page, "stops").selectOption({ index: 1 });
    await until("saved", () => of(id, "expires_at"), (n) => Number(n) > Date.now() / 1000 + 6 * 86400);
    const until1 = await list(page, "stops").inputValue();
    await load("#admin/invites/" + id);
    await at(page, "Fair");
    assert.equal(await list(page, "stops").inputValue(), until1);
    // Refused: the list goes back to what the link has.
    await page.route("**/api/admin/join-links/*", (r) => r.abort());
    await list(page, "many").selectOption({ label: "Up to 10" });
    await says(page, "That couldn’t be changed. Try again.");
    assert.equal(await list(page, "many").inputValue(), "100");
    await page.unroute("**/api/admin/join-links/*");
    await list(page, "stops").selectOption({ label: "Never" });
    await until("saved", () => of(id, "expires_at"), (n) => n === "0");
  },
  "pausing it, even if it can't be read again after": async () => {
    const { page, link: id } = await linked("Hall");
    let after = false;
    await page.route("**/api/admin/join-links", (r) => (after ? r.abort() : r.continue()));
    after = true;
    await button(page, "Pause this link").focus();
    await page.keyboard.press("Enter");
    await until("paused", () => button(page, "Turn this link back on").count());
    assert.equal(await focused(page), "Turn this link back on");
    await says(page, "Paused. No one has joined yet");
    assert.equal(of(id, "paused"), "1");
    after = false;
    await button(page, "Turn this link back on").click();
    await until("back on", () => of(id, "paused"), (p) => p === "0");
    await button(page, "Pause this link").click();
    await page.locator(".adminpage-up").click();
    await at(page, "Invites and links");
    assert.match(await row(page, "Hall").innerText(), /Paused/);
  },
  "a new address, and deleting it": async () => {
    const { page, link: id } = await linked("Leaked");
    await button(page, "Give it a new address").click();
    await until("the question", () => focused(page), (t) => t === "Replace the “Leaked” link with a new address? The old one stops working.");
    await page.keyboard.press("Escape");
    assert.ok((await focused(page)).startsWith("Give it a new address"));
    await button(page, "Give it a new address").click();
    await button(page, "Give it a new address").click();
    await until("the new one", () => hash(page), (h) => h !== "#admin/invites/" + id);
    await at(page, "Leaked");
    assert.notEqual(of(id, "revoked_at"), "0");
    const now = (await hash(page)).split("/")[2];
    assert.equal(of(now, "label"), "Leaked");
    await button(page, "Delete this link").click();
    await until("the question", () => focused(page), (t) => t === "Delete the “Leaked” link? It stops working at once.");
    await button(page, "Delete this link").click();
    await until("the list", () => hash(page), (h) => h === "#admin/invites");
    await at(page, "Invites and links");
    assert.equal(await row(page, "Leaked").count(), 0);
    assert.notEqual(of(now, "revoked_at"), "0");
    await page.goBack();
    await page.goForward();
    await at(page, "Invites and links");
  },
  "a new one": async () => {
    const { page } = await person({ at: "#admin/invites" });
    await at(page, "Invites and links");
    await row(page, "New join link…").click();
    await at(page, "New join link");
    assert.equal(await hash(page), "#admin/invites/new");
    await button(page, "Create link").click();
    await says(page, "Give the link a name first.");
    assert.equal(await page.evaluate(() => document.activeElement.id), "adminlink-name");
    await page.getByLabel("Name for the new link").fill("Open day");
    await page.locator(".adminform select").nth(0).selectOption({ label: "Up to 10" });
    // Half-written, and kept.
    await link(page, "Server").click();
    await at(page, "Server");
    await page.goBack();
    await at(page, "New join link");
    assert.equal(await page.getByLabel("Name for the new link").inputValue(), "Open day");
    await page.getByLabel("Name for the new link").press("Enter");
    await at(page, "Open day");
    const id = (await hash(page)).split("/")[2];
    assert.equal(of(id, "label || ' ' || approval || ' ' || max_joins || ' ' || expires_at"), "Open day manual 10 0");
    assert.equal(db("SELECT count(*) FROM join_links WHERE label='Open day'"), "1");
    // Back is the list, not the form it was made on.
    await page.locator(".adminpage-up").click();
    await at(page, "Invites and links");
    assert.equal(await row(page, "Open day").count(), 1);
  },
  "anyone with the link: only with a bot, and only once they've said yes": async () => {
    const { page, link: id, load } = await linked("Wide open");
    // Under the list the choice is named; on a new link it's right beside it.
    await says(page, "“Anyone with the link” needs Eleven in this space, to hand");
    // Not isDisabled(): some versions of Playwright ask the label round the list.
    assert.equal(await list(page, "who").locator("option").nth(1).evaluate((o) => o.disabled), true);
    await load("#admin/invites/new");
    await says(page, "Needs Eleven in this space, to hand");
    const bot = await member({ role: "member" });
    sql(`UPDATE users SET is_agent=1 WHERE id='${bot.id}'; INSERT INTO bot_configs(user_id,available_to_members,updated_at) VALUES('${bot.id}',1,1);`);
    await load("#admin/invites/" + id);
    await at(page, "Wide open");
    await list(page, "who").selectOption({ label: "Anyone with the link" });
    await until("the question", () => focused(page), (t) => t.startsWith("Anyone who finds this link can join."));
    await button(page, "Cancel").click();
    assert.equal(await list(page, "who").inputValue(), "manual");
    await list(page, "who").selectOption({ label: "Anyone with the link" });
    await button(page, "Let anyone in").click();
    await until("saved", () => of(id, "approval"), (a) => a === "auto");
    await until("shown", () => list(page, "who").inputValue(), (v) => v === "auto");
    await list(page, "who").selectOption({ label: "You let each person in" });
    await until("back", () => of(id, "approval"), (a) => a === "manual");
    await load("#admin/invites/new");
    await at(page, "New join link");
    await page.locator("label", { hasText: "Anyone with the link" }).click();
    await says(page, "Anyone who finds this link can join.");
  },
  "asking to join": async () => {
    const who = await linked("Choir"), { page, link: id } = who, others = await member();
    await knock(id, "Grace", "I sang alto with the old choir.", [who]);
    await knock(id, "Hugo", "", [who]);
    await knock(id, "Nobody", "sealed to someone else", [others]);
    await who.load("#admin");
    await at(page, "Overview");
    await row(page, "asking to join").click();
    await at(page, "Asking to join");
    assert.equal(await hash(page), "#admin/invites/asking");
    await says(page, "I sang alto with the old choir.");
    await says(page, "Choir link, today");
    await says(page, "You can’t read their name or note. They were locked for the people who were admins at the time.");
    // The other cases' may be listed as well.
    await page.route("**/approve", (r) => r.abort());
    await page.getByRole("button", { name: "Let Grace in" }).click();
    await until("told", () => focused(page), (t) => t === "Couldn't approve. Try again.");
    await page.unroute("**/approve");
    await page.getByRole("button", { name: "Let Grace in" }).click();
    await until("Grace to go", () => page.getByRole("button", { name: "Let Grace in" }).count(), (n) => n === 0);
    assert.equal(await page.evaluate(() => document.activeElement.tagName), "H2", "the next one");
    assert.equal(db(`SELECT count(*) FROM join_requests WHERE link_id='${id}' AND status='approved'`), "1");
    // The list changes while the focus is on somebody: it stays with them, or
    // goes to whoever's left if another admin has answered them.
    const heading = (who) => page.locator(".adminasking h2", { hasText: who }), nobody = db(`SELECT id FROM join_requests WHERE link_id='${id}' ORDER BY rowid DESC LIMIT 1`);
    const elsewhere = async () => {
      await post(`/api/admin/join-requests/${nobody}/decline`, {}, others.token);
      await until("answered elsewhere", () => heading("Someone").count(), (n) => n === 0);
    };
    await heading("Hugo").focus();
    await elsewhere();
    assert.equal(await focused(page), "Hugo");
    db(`UPDATE join_requests SET status='pending' WHERE id='${nobody}'`);
    await page.evaluate(async () => (await import("/static/adminway.js")).adminFrame({ type: "join_request_decided" }));
    await heading("Someone").waitFor();
    assert.equal(await focused(page), "Hugo");
    await heading("Someone").focus();
    await elsewhere();
    assert.equal(await focused(page), "Hugo", "the one who's left");
    await page.getByRole("button", { name: "Decline Hugo" }).click();
    await until("no one", () => focused(page), (t) => t === "No one’s waiting.");
    // Whoever came in by a link is on its page for a week.
    await page.locator(".adminpage-up").click();
    await row(page, "Choir").click();
    await at(page, "Choir");
    await says(page, "Joined lately");
    await says(page, "1 join");
  },
  "who can invite, and an admin's invite": async () => {
    const { page } = await person({ at: "#admin/invites", serviceWorkers: "block" }), can = page.getByRole("switch", { name: "Members can invite people" });
    await at(page, "Invites and links");
    const on = await can.isChecked();
    await row(page, "Members can invite people").click();
    await says(page, on ? "Only admins can invite now." : "Members can now invite people.");
    assert.equal(await can.isChecked(), !on);
    // A reading from before the change doesn't put it back.
    let held = 0;
    await page.route("**/api/admin/settings", async (r) => {
      if (r.request().method() === "POST") { await sleep(600); return r.continue(); }
      held++;
      return r.continue();
    });
    await can.press("Space");
    const refresh = () => page.evaluate(async () => (await import("/static/adminway.js")).adminFrame({ type: "join_request_decided" }));
    await refresh();
    await until("read meanwhile", () => held);
    await sleep(200);
    assert.equal(await can.isChecked(), on);
    await says(page, on ? "Members can now invite people." : "Only admins can invite now.");
    assert.equal(await can.isChecked(), on);
    await can.press("Space");
    await says(page, on ? "Only admins can invite now." : "Members can now invite people.");
    await page.unroute("**/api/admin/settings");
    await page.route("**/api/admin/settings", (r) => (r.request().method() === "POST" ? r.abort() : r.continue()));
    await can.press("Space");
    await says(page, "That couldn’t be changed. Try again.");
    assert.equal(await can.isChecked(), !on);
    await page.unroute("**/api/admin/settings");
    await button(page, "Invite an admin…").click();
    await until("the invite", () => page.locator(".sheet h2", { hasText: "Admin invite" }).isVisible());
    await page.locator("button", { hasText: /^Done$/ }).click();
    assert.ok((await focused(page)).startsWith("Invite an admin…"));
  },
  "when the links can't be read": async () => {
    const { page, load } = await person({ serviceWorkers: "block" });
    // No answer until "Try again" is pressed. Somebody asking to join in another
    // case has this page read again too, which would take the button away first.
    let back = false;
    await page.exposeFunction("__back", () => { back = true; });
    await page.route("**/api/admin/join-links", (r) => (back ? r.continue() : r.abort()));
    await load("#admin/invites");
    await says(page, "This page couldn’t be loaded. Check your connection and try again.");
    await button(page, "Try again").evaluate((b) => window.__back().then(() => b.click()));
    await says(page, "New join link…");
    assert.equal(await button(page, "Try again").count(), 0);
    await load("#admin/invites/never-was");
    await until("the list", () => hash(page), (h) => h === "#admin/invites");
  },
  "on a phone": async () => {
    const label = "The big noticeboard by the harbour, next to the ferry";
    const { page } = await linked(label, {}, { size: { width: 390, height: 844 } });
    assert.equal(await wide(page), 0, "a link fits");
    for (const [to, title] of [["", "Invites and links"], ["/asking", "Asking to join"], ["/new", "New join link"]]) {
      await page.evaluate((h) => { location.hash = h; }, "#admin/invites" + to);
      await at(page, title);
      await sleep(200);
      assert.equal(await wide(page), 0, title + " fits");
    }
  },
};

async function pictures(folder) {
  const aoife = await name(await member(), "Aoife");
  const make = async (label, more) => (await post("/api/admin/join-links", { label, ...more }, aoife.token)).id;
  const id = await make("Newsletter", { max_joins: 50 });
  await make("Poster in the hall");
  const old = await make("Open day");
  await post("/api/admin/join-links/" + old, { paused: true }, aoife.token);
  sql(`UPDATE join_links SET joins=12 WHERE id='${id}'; UPDATE join_links SET joins=3 WHERE id='${old}'`);
  await knock(id, "Grace", "I sang alto with the old choir.", [aoife]);
  await knock(id, "Hugo", "Ben told me about you.", [aoife]);
  const looks = ["light", "dark"].flatMap((colorScheme) => [["wide", { width: 1280, height: 900 }], ["phone", { width: 390, height: 844 }]].map(([kind, size]) => [kind, size, colorScheme]));
  await Promise.all(looks.map(async ([kind, size, colorScheme]) => {
    const { page, load } = await browse(aoife, { name: "Aoife", size, colorScheme, locale: "en-GB", deviceScaleFactor: 2 });
    for (const [to, title, what] of [["", "Invites and links", "invites"], ["/asking", "Asking to join", "asking"], ["/" + id, "Newsletter", "link"], ["/new", "New join link", "new"]]) {
      await load("#admin/invites" + to);
      await at(page, title);
      await sleep(900);
      await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-${what}.png` });
    }
  }));
}

await run(cases, pictures);
