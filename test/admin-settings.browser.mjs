// 🤖 Admin's Name and photo, and Server, in a real browser and against a real
// space.
//
//   go build -o /tmp/lchat ./cmd/lchat && node test/admin-settings.browser.mjs /tmp/lchat
//
// admin-page.browser.mjs says how to use other browsers and take pictures.
import assert from "node:assert/strict";
import * as C from "../web/static/crypto.js";
import { at, browse, ENGINE, focused, hash, member, name, person, run, sleep, SPACE, sql, until } from "./adminbrowser.mjs";

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const field = (page, words, n = 0) => page.locator(".adminpage-main").getByLabel(words, { exact: true }).nth(n);
const text = (page) => page.locator(".adminpage-main").innerText();
const says = (page, words) => until("it says " + words, () => text(page), (t) => t.includes(words));
const told = (page, words) => until("told " + words, () => page.locator(".admindone:visible").innerText(), (t) => t === words);
const config = (key) => String(sql(`SELECT value FROM config WHERE key='${key}'`)).trim();
const put = (key, value) => sql(`INSERT INTO config(key,value) VALUES('${key}','${value}') ON CONFLICT(key) DO UPDATE SET value=excluded.value`);
const wide = (page) => page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });
const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64");
const choose = async (page, words) => {
  // Playwright's Firefox says the chooser was cancelled before it gives the
  // file, which no real one does.
  if (ENGINE === "firefox") await page.evaluate(() => Object.defineProperty(HTMLInputElement.prototype, "oncancel", { configurable: true, set() {} }));
  const [chooser] = await Promise.all([page.waitForEvent("filechooser"), button(page, words).click()]);
  await chooser.setFiles({ name: "choir.png", mimeType: "image/png", buffer: png });
};

// The cases share one space, and all of these change it, so they take turns.
let turn = Promise.resolve();
const alone = (f) => () => (turn = turn.catch(() => {}).then(f));
const settings = (topic, opts) => person({ at: "#admin/" + topic, serviceWorkers: "block", ...opts });

const cases = {
  "the name, and the rest of the words": alone(async () => {
    const { page, load } = await settings("profile");
    await at(page, "Name and photo");
    await until("there", () => field(page, "Name").isVisible());
    await field(page, "Name").fill("Harbour Choir");
    await field(page, "Description").fill("Tuesdays at 7.");
    await field(page, "Name", 1).fill("Aoife");
    await field(page, "Email").fill("not an address");
    await button(page, "Save").click();
    await told(page, "That couldn’t be saved. A name can be up to 60 characters long, and the email address has to be a real one.");
    assert.notEqual(config("group_name"), "Harbour Choir");
    assert.equal(await field(page, "Email").inputValue(), "not an address", "what was written is still there");
    await field(page, "Email").fill("hello@harbourchoir.example");
    await page.keyboard.press("Enter"); // as in any form
    await told(page, "Saved.");
    assert.deepEqual(["group_name", "group_description", "admin_name", "admin_email"].map(config), ["Harbour Choir", "Tuesdays at 7.", "Aoife", "hello@harbourchoir.example"]);
    await load("#admin/profile");
    await until("filled in", () => field(page, "Name").inputValue(), (v) => v === "Harbour Choir");
    assert.equal(await field(page, "Name", 1).inputValue(), "Aoife");
    // Emptying one empties it.
    await field(page, "Name", 1).fill("");
    await button(page, "Save").click();
    await told(page, "Saved.");
    assert.equal(config("admin_name"), "");
    assert.equal(config("group_name"), "Harbour Choir");
  }),
  "60 characters, whatever they are": alone(async () => {
    const { page } = await settings("profile"), long = "Ó".repeat(60);
    await until("there", () => field(page, "Name").isVisible());
    await field(page, "Name").fill(long);
    await button(page, "Save").click();
    await told(page, "Saved.");
    assert.equal(config("group_name"), long);
  }),
  "a description as long as its box takes, whatever it's written in": alone(async () => {
    const { page } = await settings("profile"), long = "語".repeat(500);
    await until("there", () => field(page, "Name").isVisible());
    await field(page, "Name").fill("Harbour Choir");
    await field(page, "Description").fill("");
    await field(page, "Description").click();
    await page.keyboard.insertText(long + "x");
    assert.equal(await field(page, "Description").inputValue(), long, "and no more");
    await button(page, "Save").click();
    await told(page, "Saved.");
    assert.equal(config("group_description"), long);
  }),
  "what's being written isn't touched, and nor is what another admin changed": alone(async () => {
    const { page } = await settings("profile");
    await until("there", () => field(page, "Name").isVisible());
    await field(page, "Description").fill("Half a sen");
    put("group_name", "Renamed meanwhile");
    // Something happens in the space, which has the page read again.
    await page.evaluate(async () => (await import("/static/adminway.js")).adminFrame({ type: "report_filed" }));
    await until("the new name", () => field(page, "Name").inputValue(), (v) => v === "Renamed meanwhile");
    assert.equal(await field(page, "Description").inputValue(), "Half a sen");
    await page.evaluate(() => { location.hash = "#admin/server"; });
    await at(page, "Server");
    await page.goBack();
    await at(page, "Name and photo");
    assert.equal(await field(page, "Description").inputValue(), "Half a sen");
    put("group_name", "And again");
    await button(page, "Save").click();
    await told(page, "Saved.");
    assert.equal(config("group_name"), "And again");
    assert.equal(config("group_description"), "Half a sen");
  }),
  "it couldn't be saved": alone(async () => {
    const { page } = await settings("profile");
    await until("there", () => field(page, "Name").isVisible());
    await page.route("**/api/admin/group", (r) => r.abort());
    await field(page, "Name").fill("Lost on the way");
    await button(page, "Save").click();
    await told(page, "That couldn’t be changed. Try again.");
    assert.equal(await field(page, "Name").inputValue(), "Lost on the way");
    await page.unroute("**/api/admin/group");
    await button(page, "Save").click();
    await told(page, "Saved.");
    assert.equal(config("group_name"), "Lost on the way");
  }),
  "the photo, its description, and the invitation": alone(async () => {
    const { page } = await settings("profile");
    await until("there", () => button(page, "Upload photo").count());
    assert.equal(await button(page, "Describe it").count(), 0, "there's nothing to describe");
    await choose(page, "Upload photo");
    await told(page, "Photo saved.");
    await until("it's shown", () => page.locator(".adminphoto img:visible").count());
    await button(page, "Describe it").click();
    assert.equal(await page.evaluate(() => document.activeElement.id), "adminphoto-alt");
    await page.keyboard.type("Twenty people in red scarves");
    await page.keyboard.press("Enter");
    await told(page, "Saved.");
    assert.equal(config("server_avatar_alt"), "Twenty people in red scarves");
    assert.equal(await focused(page), "Describe it");
    // Escape closes the box, not the page.
    await button(page, "Describe it").click();
    await page.keyboard.press("Escape");
    assert.equal(await page.locator("#adminphoto-alt:visible").count(), 0);
    assert.equal(await page.locator(".adminpage").count(), 1);
    // Another photo keeps the description.
    await choose(page, "Change photo");
    await told(page, "Photo saved.");
    assert.equal(config("server_avatar_alt"), "Twenty people in red scarves");
    await button(page, "See the invitation").click();
    assert.equal(await button(page, "See the invitation").getAttribute("aria-expanded"), "true");
    await field(page, "Name").fill("Written just now");
    await field(page, "Description").fill("All welcome");
    const invitation = page.locator("#adminprofile-invite");
    await until("as it's written", () => invitation.innerText(), (t) => t.includes("You're invited to Written just now") && t.includes("All welcome"));
    assert.equal(await invitation.locator("img:visible").getAttribute("alt"), "Twenty people in red scarves");
    await button(page, "Remove").click();
    await told(page, "Photo removed.");
    assert.equal(await focused(page), "Upload photo");
    assert.equal(await invitation.locator("img:visible").count(), 0);
  }),
  "sealing it, changing it while it's sealed, and undoing that": alone(async () => {
    const { page, load } = await settings("profile"), seal = page.getByRole("switch", { name: "Seal the space's name and photo" });
    await until("there", () => field(page, "Name").isVisible());
    await field(page, "Name").fill("Quiet Choir");
    await button(page, "Save").click();
    await told(page, "Saved.");
    await choose(page, "Upload photo");
    await told(page, "Photo saved.");
    await seal.focus();
    await page.keyboard.press(" ");
    await told(page, "Sealed. Invite links you make from now on will open it.");
    assert.equal(config("branding_sealed"), "1");
    assert.equal(config("group_name"), "", "the server can't read it");
    assert.equal(await seal.evaluate((el) => el === document.activeElement), true);
    await field(page, "Name").fill("Quieter Choir");
    await field(page, "Name", 1).fill("Aoife");
    await field(page, "Email").fill("nonsense");
    await button(page, "Save").click();
    await told(page, "That couldn’t be saved. A name can be up to 60 characters long, and the email address has to be a real one.");
    await field(page, "Email").fill("aoife@choir.example");
    await button(page, "Save").click();
    await told(page, "Saved.");
    await button(page, "Describe it").click();
    await page.keyboard.type("A harbour");
    await page.keyboard.press("Enter");
    await told(page, "Saved.");
    await choose(page, "Change photo");
    await told(page, "Photo saved.");
    for (const key of ["group_name", "admin_name", "admin_email", "server_avatar_alt"]) assert.equal(config(key), "", key);
    await load("#admin/profile");
    await until("opened here", () => field(page, "Name").inputValue(), (v) => v === "Quieter Choir");
    assert.equal(await field(page, "Name", 1).inputValue(), "Aoife");
    await until("the photo too", () => page.locator(".adminphoto img:visible").getAttribute("alt"), (a) => a === "A harbour");
    await seal.click();
    await told(page, "Not sealed any more. If you had a photo, add it again.");
    assert.equal(config("branding_sealed"), "");
    assert.equal(config("group_name"), "Quieter Choir");
    assert.equal(await page.locator(".adminphoto img:visible").count(), 0);
    await page.route("**/branding/seal", (r) => r.abort());
    await seal.click();
    await told(page, "That couldn’t be changed. Try again.");
    assert.equal(await seal.isChecked(), false);
  }),
  "updates, on a server of your own": alone(async () => {
    const { page } = await settings("server");
    const auto = page.getByRole("switch", { name: "Install updates automatically" }), major = page.locator('select[data-key="major"]');
    await until("there", () => auto.count());
    assert.equal(await auto.isChecked(), true);
    assert.equal(await page.getByRole("switch").count(), 1, "nothing about downloading while they're installed");
    await auto.focus();
    await page.keyboard.press(" ");
    await until("off", () => config("update_auto"), (v) => v === "0");
    const download = page.getByRole("switch", { name: "Download new versions automatically" });
    await until("asked now", () => download.count());
    assert.equal(await auto.evaluate((el) => el === document.activeElement), true);
    await download.click();
    await until("off too", () => config("update_download"), (v) => v === "0");
    await auto.click();
    await until("on", () => config("update_auto"), (v) => v === "1");
    await major.selectOption({ label: "Wait for me" });
    await until("this version's", () => config("update_major"), (v) => /^\d+$/.test(v));
    await major.selectOption({ label: "Install them too" });
    await until("all", () => config("update_major"), (v) => v === "");
    await page.route("**/api/admin/settings", (r) => (r.request().method() === "POST" ? r.abort() : r.continue()));
    await auto.click();
    await told(page, "That couldn’t be changed. Try again.");
    assert.equal(await auto.isChecked(), true);
    await major.selectOption({ label: "Wait for me" });
    await until("back", () => major.inputValue(), (v) => v === "");
  }),
  "a big version that's waiting, and a space kept on one": alone(async () => {
    const { page, load } = await settings("server");
    let more = { build: "aaa1111", semver: "1.4.0", checked_at: 5, available_version: "bbb2222", available_semver: "2.0.0", major_held: true };
    await page.route("**/api/admin/settings", async (r) => {
      if (r.request().method() === "POST") return r.continue();
      try {
        const res = await r.fetch();
        await r.fulfill({ response: res, json: { ...(await res.json()), update: more } });
      } catch {} // the page was left meanwhile
    });
    put("update_major", "1");
    put("update_channel", "beta");
    await load("#admin/server");
    await says(page, "Version 2.0 is ready, and is waiting for you.");
    await page.locator('select[data-key="major"]').selectOption({ label: "Install them too" });
    more = { ...more, major_held: undefined };
    await until("no longer", () => text(page), (t) => !t.includes("waiting for you") && t.includes("New version"));
    more = { ...more, available_version: "aaa1111" };
    await load("#admin/server");
    await says(page, "Up to date");
    put("update_pin", "c7c211d6");
    await load("#admin/server");
    await says(page, "This space is being kept on version c7c211d6, so updates aren’t installed.");
    assert.equal(await page.getByRole("switch").count(), 0);
    await button(page, "Start updates again").click();
    await until("let go", () => config("update_pin"), (v) => v === "");
    assert.equal(config("update_channel"), "beta", "the channel somebody picked is kept");
    await until("the switch has the focus", () => page.evaluate(() => document.activeElement.dataset.key), (k) => k === "auto");
  }),
  "a space Eleven hosts": alone(async () => {
    const { page, load } = await settings("server");
    await page.addInitScript(() => Object.defineProperty(window, "__entitlement", { get: () => "paid", set: () => {} }));
    await load("#admin/server");
    await says(page, "Updates are installed for you.");
    assert.equal(await page.getByRole("switch").count(), 0);
    await load("#admin/profile");
    await says(page, "While it’s off, the name can also be seen by the Eleven team.");
  }),
  "a test notification": alone(async () => {
    const { page } = await settings("server");
    await button(page, "Send test notification").click();
    await told(page, "Sent to 0 devices.");
    await page.route("**/api/admin/test-push", (r) => r.fulfill({ json: { ok: true, sent: 1 } }));
    await button(page, "Send test notification").click();
    await told(page, "Sent to 1 device.");
    await page.unroute("**/api/admin/test-push");
    await page.route("**/api/admin/test-push", (r) => r.abort());
    await button(page, "Send test notification").click();
    await told(page, "Couldn't send test");
  }),
  "names and photos that won't open": alone(async () => {
    const { page, load } = await settings("server"), held = () => String(sql("SELECT count(*) FROM instance_keys")).trim();
    await row(page, "Names and photos won’t open").click();
    await at(page, "Names and photos won’t open");
    assert.equal(await hash(page), "#admin/server/repair");
    await button(page, "Start with a new key…").click();
    await until("the question", () => focused(page), (t) => t === "Start with a new key? What’s listed above can’t be brought back.");
    await page.keyboard.press("Escape");
    assert.equal(await focused(page), "Start with a new key…");
    assert.notEqual(held(), "0", "nothing yet");
    await page.route("**/instance-key/reset", (r) => r.abort());
    await button(page, "Start with a new key…").click();
    await button(page, "Start with a new key").click();
    await until("told", () => focused(page), (t) => t === "That couldn’t be changed. Try again.");
    await page.unroute("**/instance-key/reset");
    // Only up to the server here: the other cases need the key they have.
    await page.route("**/instance-key/reset", (r) => r.fulfill({ json: { ok: true } }));
    await button(page, "Start with a new key…").click();
    await button(page, "Start with a new key").click();
    await until("told", () => focused(page), (t) => t === "Done. A new key has been made, and names will come back as people open Eleven.");
    await page.locator(".adminpage-up").click();
    await at(page, "Server");
    await load("#admin/server/something-else");
    await until("the topic instead", () => hash(page), (h) => h === "#admin/server");
  }),
  "when the settings can't be read": alone(async () => {
    const { page, load } = await settings("people");
    let back = false;
    await page.exposeFunction("__back", () => { back = true; });
    await page.route("**/api/admin/settings", (r) => (back ? r.continue() : r.abort()));
    await load("#admin/profile");
    await says(page, "This page couldn’t be loaded. Check your connection and try again.");
    assert.equal(await button(page, "Save").count(), 0);
    await button(page, "Try again").evaluate((b) => window.__back().then(() => b.click()));
    await until("there", () => field(page, "Name").isVisible());
    await until("only that", () => button(page, "Try again").count(), (n) => n === 0);
  }),
  "on a phone": alone(async () => {
    const { page } = await settings("profile", { size: { width: 390, height: 844 } });
    await until("there", () => field(page, "Name").isVisible());
    await button(page, "See the invitation").click();
    for (const to of ["profile", "server", "server/repair"]) {
      await page.evaluate((h) => { location.hash = h; }, "#admin/" + to);
      await sleep(300);
      assert.equal(await wide(page), 0, to + " fits");
    }
  }),
};

async function pictures(folder) {
  const aoife = await name(await member(), "Aoife");
  put("group_name", "Harbour Choir");
  put("group_description", "Tuesdays at 7 in the old boathouse. Everyone sings.");
  put("admin_name", "Aoife");
  put("admin_email", "hello@harbourchoir.example");
  const looks = ["light", "dark"].flatMap((colorScheme) => [["wide", { width: 1280, height: 1000 }], ["phone", { width: 390, height: 844 }]].map(([kind, size]) => [kind, size, colorScheme]));
  await Promise.all(looks.map(async ([kind, size, colorScheme]) => {
    const { page, load } = await browse(aoife, { name: "Aoife", size, colorScheme, locale: "en-GB", deviceScaleFactor: 2 });
    for (const [to, title, what] of [["profile", "Name and photo", "profile"], ["server", "Server", "server"], ["server/repair", "Names and photos won’t open", "repair"]]) {
      await load("#admin/" + to);
      await at(page, title);
      await sleep(900);
      await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-${what}.png` });
      if (what !== "profile") continue;
      await button(page, "See the invitation").click();
      await page.locator("#adminprofile-invite").scrollIntoViewIfNeeded();
      await sleep(300);
      await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-invitation.png` });
    }
  }));
}

await run(cases, pictures);
