// 🤖 Admin's Access levels: the levels, who's in each, what one costs, and how
// the space is paid, checked in the database and not only on the page.
//
//   go build -o /tmp/lchat ./cmd/lchat && node test/admin-levels.browser.mjs /tmp/lchat
import assert from "node:assert/strict";
import { at, hash, link, member, name, person, post, run, sleep, SPACE, sql, title, until } from "./adminbrowser.mjs";

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const members = (page) => page.locator(".adminpage-main a.adminrow:visible", { hasText: /^Members/ }); // "Members choose" is one of the choices
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const field = (page, words) => page.locator(".adminpage-main :is(input, textarea, select):visible").and(page.getByLabel(words, { exact: true }));
const list = (page, key) => page.locator(`.adminpage-main select[data-key="${key}"]:visible`);
const toggle = (page, who) => page.locator(`.adminpage-main input[data-key="${who.id}"]`);
const text = (page) => page.locator(".adminpage-main").innerText();
const says = (page, words) => until("it says " + words, () => text(page), (t) => t.includes(words));
const db = (q) => String(sql(q)).trim();
const wide = (page) => page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });
const opened = (to = "", opts) => person({ at: "#admin/levels" + to, serviceWorkers: "block", ...opts });

const level = async (called, who) => {
  const { id } = await post("/api/tiers", { token: who.token, name: called });
  assert.ok(id);
  return id;
};
const isIn = (id) => db(`SELECT user_id FROM user_tiers WHERE tier_id='${id}' ORDER BY user_id`).split("\n").filter(Boolean);
const keys = (id) => db(`SELECT user_id FROM tier_keys WHERE tier_id='${id}' ORDER BY user_id`).split("\n").filter(Boolean);
const someone = async (called) => name(await member({ role: "member" }), called);

// This space can't take payments: that needs Stripe's keys. So the page is told
// it can, and what it sends is looked at here.
async function paid(page, { account = "", connect = true } = {}) {
  const pay = { account, prices: [] };
  await page.route("**/api/admin/billing?**", (r) => r.fulfill({ json: { platform: true, available: !!pay.account, account: !!pay.account, account_id: pay.account } }));
  await page.route("**/api/oauth/config?**", (r) => r.fulfill({ json: connect ? { client_id: "ca_1", authorize_url: "https://stripe.invalid/authorize", redirect_uri: "https://relay.invalid/back" } : {} }));
  return pay;
}

const cases = {
  "making one, putting people in it, and deleting it": async () => {
    const { page, id: me } = await opened();
    const [aoife, ben] = [await someone("Aoife Byrne"), await someone("Ben Hale")];
    await at(page, "Access levels");
    await row(page, "New level…").click();
    await at(page, "New level");
    await button(page, "Make this level").click();
    await says(page, "Give the level a name first.");
    assert.equal(await page.evaluate(() => document.activeElement.id), "adminlevel-name");
    await field(page, "Name").fill("Sopranos");
    // Half-written, and kept.
    await link(page, "Server").click();
    await at(page, "Server");
    await page.goBack();
    await at(page, "New level");
    assert.equal(await field(page, "Name").inputValue(), "Sopranos");
    await page.route("**/api/tiers", (r) => (r.request().method() === "POST" ? r.abort() : r.continue()));
    await button(page, "Make this level").click();
    await says(page, "The level couldn’t be made. Try again.");
    await page.unroute("**/api/tiers");
    await button(page, "Make this level").click();
    await at(page, "Sopranos");
    const id = (await hash(page)).slice("#admin/levels/level-".length);
    assert.equal(db(`SELECT name FROM tiers WHERE id='${id}'`), "Sopranos");
    await says(page, "To keep a group to this level, you need to be in it yourself.");
    // The people in it. The first gets the key, made here, and this admin keeps none.
    await members(page).click();
    await at(page, "Members");
    await until("they're listed", () => toggle(page, aoife).count(), (n) => n === 1);
    await toggle(page, aoife).press("Space");
    await until("in it", () => isIn(id), (l) => l.join() === aoife.id);
    await until("with the key", () => keys(id), (l) => l.join() === aoife.id);
    await until("shown", () => toggle(page, aoife).isChecked());
    assert.ok(!(await page.evaluate(async (id) => (await import("/static/shellstate.js")).tierKeyB64[id], id)), "no copy of the key for whoever only set it up");
    // Ben's has to come from Aoife, who isn't here.
    await toggle(page, ben).press("Space");
    await until("Ben too", () => isIn(id).length, (n) => n === 2);
    await until("his key is on its way", () => row(page, "Ben Hale").innerText(), (t) => t.includes("Waiting for their key"));
    assert.deepEqual(keys(id), [aoife.id]);
    // Without Aoife nobody could ever open it: that's asked first.
    await toggle(page, aoife).press("Space");
    await says(page, "Remove Aoife Byrne from this level? Nobody else has the key to it yet, so it could never be used again.");
    await button(page, "Cancel").click();
    await until("back", () => page.evaluate(() => document.activeElement.dataset.key), (k) => k === aoife.id);
    assert.equal(await toggle(page, aoife).isChecked(), true);
    assert.equal(isIn(id).length, 2);
    // Ben can go without a question.
    await toggle(page, ben).press("Space");
    await until("Ben's out", () => isIn(id), (l) => l.join() === aoife.id);
    // A refusal puts it back.
    await page.route("**/api/tiers/*/members", (r) => r.abort());
    await toggle(page, ben).press("Space");
    await says(page, "That couldn’t be changed. Try again.");
    assert.equal(await toggle(page, ben).isChecked(), false);
    await page.unroute("**/api/tiers/*/members");
    await toggle(page, aoife).press("Space");
    await button(page, "Remove from this level").click();
    // Its key has gone with her, so the page of its people has nothing to do.
    await at(page, "Sopranos");
    await says(page, "This level can’t be used any more, because the last person in it has left. Delete it and make a new one.");
    assert.equal(await members(page).count(), 0);
    await button(page, "Delete this level").click();
    await says(page, "Delete “Sopranos”? The people in it stay in the space.");
    assert.doesNotMatch(await text(page), /Stripe\./);
    await button(page, "Delete this level").click();
    await at(page, "Access levels");
    assert.equal(db(`SELECT count(*) FROM tiers WHERE id='${id}'`), "0");
    await until("off the list", () => row(page, "Sopranos").count(), (n) => n === 0);
    assert.ok(me);
  },
  "an admin who's in it gives the others their keys": async () => {
    const who = await opened(), { page } = who, id = await level("Altos", who);
    const people = [await someone("Cara Dunne"), await someone("Dan Egan"), await someone("Eve Foley")];
    await who.load("#admin/levels/members-" + id);
    await at(page, "Members");
    await until("they're listed", () => toggle(page, people[2]).count(), (n) => n === 1);
    // All at once, themselves among them: one key, and everybody has it.
    for (const p of [who, ...people]) await toggle(page, p).press("Space");
    await until("all in", () => isIn(id).length, (n) => n === 4);
    await until("all with a key", () => keys(id).length, (n) => n === 4);
    assert.ok(await page.evaluate(async (id) => (await import("/static/shellstate.js")).tierKeyB64[id], id));
    for (const p of [who, ...people]) await until("shown", () => toggle(page, p).isChecked());
    await page.locator(".adminsearch:visible").fill("dan");
    await until("only Dan", () => page.locator(".adminpage-main .adminswitch:visible").count(), (n) => n === 1);
    await page.locator(".adminsearch:visible").fill("nobody");
    await says(page, "No one here has that name.");
    await page.locator(".adminpage-up").click();
    await at(page, "Altos");
    assert.doesNotMatch(await text(page), /you need to be in it/);
    assert.match(await members(page).innerText(), /4/);
    await list(page, "see").selectOption({ label: "Only its members" });
    await until("saved", () => db(`SELECT visibility FROM tiers WHERE id='${id}'`), (v) => v === "hidden");
    await page.route("**/api/tiers/*/policy", (r) => r.abort());
    await list(page, "see").selectOption({ label: "Everyone" });
    await says(page, "That couldn’t be changed. Try again.");
    await until("back", () => list(page, "see").inputValue(), (v) => v === "hidden");
  },
  "one that's no longer for sale, and still paid for": async () => {
    const who = await opened(), { page } = who, id = await level("Reeds", who);
    const [pays, not] = [await someone("Flo Gray"), await someone("Gus Hill")];
    for (const p of [pays, not]) sql(`INSERT INTO user_tiers(tier_id,user_id,created_at) VALUES('${id}','${p.id}',1);`);
    // As the server says it to an admin (internal/messenger/levelpeople.go).
    await page.route("**/api/tiers?**", async (r) => {
      const res = await r.fetch(), got = await res.json();
      for (const t of got.tiers) if (t.id === id) t.paying = [pays.id];
      await r.fulfill({ response: res, json: got });
    });
    await who.load("#admin/levels/level-" + id);
    await button(page, "Delete this level").click();
    await says(page, "Delete “Reeds”? The people in it stay in the space. Any monthly or yearly payments for it stop straight away. Nothing is refunded automatically.");
    await button(page, "Cancel").click();
    await members(page).click();
    await until("they're listed", () => toggle(page, pays).count(), (n) => n === 1);
    await toggle(page, pays).press("Space");
    await says(page, "Remove Flo Gray from this level? Any monthly or yearly payment they make for it stops straight away.");
    await button(page, "Cancel").click();
    await toggle(page, not).press("Space");
    await until("out, with nothing asked", () => isIn(id), (l) => l.join() === pays.id);
  },
  "one that a group is kept to isn't deleted": async () => {
    const who = await opened(), { page } = who, id = await level("Tenors", who);
    await who.load("#admin/levels/level-" + id);
    await at(page, "Tenors");
    sql(`UPDATE threads SET open_tier='${id}' WHERE id='${who.thread}'`);
    await button(page, "Delete this level").click();
    await button(page, "Delete this level").click();
    await says(page, "A group is still kept to this level. Change the group first.");
    assert.equal(db(`SELECT count(*) FROM tiers WHERE id='${id}'`), "1");
  },
  "putting a price on it": async () => {
    const who = await opened(), { page } = who, id = await level("Patrons", who), fern = await someone("Fern Gray");
    await paid(page, { account: "acct_1" });
    await page.reload();
    await row(page, "Patrons").click();
    await at(page, "Patrons");
    assert.match(await row(page, "Price").innerText(), /Not for sale/);
    await row(page, "Price").click();
    await at(page, "Price");
    await field(page, "Amount").fill("a fiver");
    await button(page, "Save").click();
    await says(page, "Enter an amount, such as 5 or 7.50.");
    await field(page, "Amount").fill("7.50");
    await list(page, "currency").selectOption("gbp");
    await list(page, "billed").selectOption("year");
    await button(page, "Save").click();
    await says(page, "Saved.");
    assert.equal(db(`SELECT price_cents||currency||interval FROM tiers WHERE id='${id}'`), "750gbpyear");
    await page.locator(".adminpage-up").click();
    await at(page, "Patrons");
    await until("its price", () => row(page, "Price").innerText(), (t) => t.includes("£7.50 a year"));
    // Someone who may be paying isn't taken out without a word about it.
    await post(`/api/tiers/${id}/members`, { token: who.token, user_id: fern.id });
    await post(`/api/tiers/${id}/members`, { token: who.token, user_id: who.id });
    await page.reload();
    await at(page, "Patrons");
    await button(page, "Delete this level").click();
    await says(page, "Any monthly or yearly payments for it stop straight away. Nothing is refunded automatically.");
    await button(page, "Cancel").click();
    await members(page).click();
    await toggle(page, fern).press("Space");
    await says(page, "Remove Fern Gray from this level?");
    await says(page, "Any monthly or yearly payment they make for it stops straight away. Nothing is refunded automatically.");
    await button(page, "Remove from this level").click();
    await until("out", () => isIn(id), (l) => l.join() === who.id);
    await until("shown", () => toggle(page, fern).isChecked(), (on) => !on);
    await page.locator(".adminpage-up").click();
    await row(page, "Price").click();
    await at(page, "Price");
    assert.equal(await field(page, "Amount").inputValue(), "7.50");
    await button(page, "Stop selling it").click();
    await until("not for sale", () => db(`SELECT price_cents FROM tiers WHERE id='${id}'`), (v) => v === "0");
    await until("no more to stop", () => button(page, "Stop selling it").count(), (n) => n === 0);
    assert.equal(await field(page, "Amount").inputValue(), "");
  },
  "connecting Stripe, and coming back": async () => {
    const { page } = await opened();
    await until("the list", () => row(page, "New level…").count());
    assert.equal(await row(page, "Stripe").count(), 0, "nothing about it where it isn't offered");
    const pay = await paid(page);
    await page.reload();
    await until("offered", () => row(page, "Connect Stripe account").innerText(), (t) => t.includes("So members can pay for a level. 5.5% goes to Eleven."));
    let asked = "";
    await page.route("https://stripe.invalid/**", (r) => { asked = r.request().url(); return r.fulfill({ contentType: "text/html", body: "Stripe" }); });
    await button(page, "Connect Stripe account").click();
    await until("at Stripe", () => asked);
    // Back at the chats, as the relay leaves them.
    const back = async (more) => {
      await page.goto(SPACE + "/api/version");
      await page.evaluate((more) => sessionStorage.setItem("lchat_oauth", JSON.stringify({ service: "stripe", billing: true, ...more })), more);
      await page.goto(SPACE + "/");
      await at(page, "Access levels");
    };
    await back({ error: "access_denied" });
    await says(page, "Stripe wasn’t connected.");
    await page.route("**/api/admin/billing/account", (r) => { pay.account = JSON.parse(r.request().postData()).account; return r.fulfill({ json: { ok: true } }); });
    await back({ billingAccount: "acct_9" });
    await says(page, "Stripe is connected. You can put a price on a level now.");
    await until("which one", () => row(page, "Change Stripe account").innerText(), (t) => t.includes("Connected as acct_9. 5.5% of each payment goes to Eleven."));
    await link(page, "Server").click();
    await at(page, "Server");
    await link(page, "Access levels").click();
    await at(page, "Access levels");
    assert.doesNotMatch(await text(page), /Stripe is connected/, "said once");
  },
  "donations and contribute": async () => {
    const { page } = await opened();
    await row(page, "Donations").click();
    await at(page, "Donations");
    await until("the settings", () => page.locator(".adminapp textarea:visible").inputValue(), (v) => v.startsWith("Thanks"));
    await page.locator(".adminapp input[type=text]:visible").fill("Tip jar");
    await page.locator(".adminpage-up").click();
    await at(page, "Access levels");
    await row(page, "Contribute").click();
    await at(page, "Contribute");
    await until("the settings", () => page.locator(".adminapp textarea:visible").count());
    await page.locator(".adminapp textarea:visible").fill("Baking\nDriving");
    await button(page, "Save Contribute settings").click();
    await says(page, "Contribute settings saved.");
    await page.goBack();
    await row(page, "Donations").click();
    await until("half-written, and kept", () => page.locator(".adminapp input[type=text]:visible").inputValue(), (v) => v === "Tip jar");
    await button(page, "Save donations").click();
    await says(page, "Donation settings saved.");
  },
  "when it can't be read": async () => {
    const { page } = await person({ serviceWorkers: "block" });
    await page.route("**/api/tiers?**", (r) => r.abort());
    await page.evaluate(() => { location.hash = "#admin/levels"; });
    await says(page, "This page couldn’t be loaded. Check your connection and try again.");
    await page.unroute("**/api/tiers?**");
    await button(page, "Try again").click();
    await until("the list", () => row(page, "New level…").count());
    // One that isn't there goes back to the list.
    await page.evaluate(() => { location.hash = "#admin/levels/level-never-was"; });
    await until("the list again", () => hash(page), (h) => h === "#admin/levels");
    assert.equal(await title(page), "Access levels");
  },
  "on a phone": async () => {
    const who = await opened("", { size: { width: 390, height: 844 } }), { page } = who, id = await level("The friends and families of the Harbour Choir", who);
    await paid(page, { account: "acct_1" });
    for (const [to, called] of [["", "Access levels"], ["/level-" + id, "The friends and families of the Harbour Choir"], ["/members-" + id, "Members"], ["/price-" + id, "Price"], ["/new", "New level"], ["/donations", "Donations"], ["/contribute", "Contribute"]]) {
      await who.load("#admin/levels" + to);
      await at(page, called);
      await sleep(300);
      assert.equal(await wide(page), 0, called + " fits");
    }
    assert.deepEqual(who.errors, []);
  },
};

await run(cases, async (folder) => {
  const who = await opened(), { page } = who;
  for (const n of ["Sopranos", "Committee"]) await level(n, who);
  const people = [await someone("Aoife Byrne"), await someone("Ben Hale"), await someone("Cara Dunne")];
  const id = db("SELECT id FROM tiers WHERE name='Sopranos'");
  await paid(page, { account: "acct_1" });
  sql(`UPDATE tiers SET price_cents=500, currency='eur', interval='month' WHERE id='${id}'`);
  await who.load("#admin/levels/members-" + id);
  for (const p of people.slice(0, 2)) await toggle(page, p).press("Space");
  await until("in", () => isIn(id).length, (n) => n === 2);
  for (const [size, w, h] of [["wide", 1200, 900], ["phone", 390, 844]]) {
    await page.setViewportSize({ width: w, height: h });
    for (const scheme of ["light", "dark"]) {
      await page.emulateMedia({ colorScheme: scheme });
      for (const [to, called] of [["", "levels"], ["/level-" + id, "level"], ["/members-" + id, "members"], ["/price-" + id, "price"], ["/new", "new"], ["/donations", "donations"], ["/contribute", "contribute"]]) {
        await who.load("#admin/levels" + to);
        await sleep(700);
        await page.screenshot({ path: `${folder}/${called}-${size}-${scheme}.png` });
      }
    }
  }
});
