// 🤖 Two browsers signed in as admins of one space, whose name and photo are
// sealed (docs/no-plaintext.md) or stop being: neither may undo what the other
// has done.
//
//   go build -o /tmp/lchat ./cmd/lchat && node test/admin-sealing.browser.mjs /tmp/lchat
//
// admin-page.browser.mjs says how to use other browsers.
import assert from "node:assert/strict";
import { browse, embedded, ENGINE, member, run, sleep, sql, until } from "./adminbrowser.mjs";

const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const field = (page, words, n = 0) => page.locator(".adminpage-main").getByLabel(words, { exact: true }).nth(n);
const told = (page, words) => until("told " + words, () => page.locator(".admindone:visible").innerText(), (t) => t === words);
const config = (key) => String(sql(`SELECT value FROM config WHERE key='${key}'`)).trim();
const put = (key, value) => sql(`INSERT INTO config(key,value) VALUES('${key}','${value}') ON CONFLICT(key) DO UPDATE SET value=excluded.value`);
const seal = (page) => page.getByRole("switch", { name: "Seal the space's name and photo" });
const SEALED = "Sealed. Invite links you make from now on will open it.", UNSEALED = "Not sealed any more. If you had a photo, add it again.", FAILED = "That couldn’t be changed. Try again.";
const READABLE = ["group_name", "group_description", "admin_name", "admin_email", "server_avatar_alt"];
const flip = async (page) => {
  const want = !(await seal(page).isChecked());
  await seal(page).click();
  await told(page, want ? SEALED : UNSEALED);
};
const save = async (page, words, value, n) => {
  await field(page, words, n).fill(value);
  await button(page, "Save").click();
  await told(page, "Saved.");
};
const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64");
const choose = async (page, press) => {
  // Playwright's Firefox says the chooser was cancelled before it gives the file.
  if (ENGINE === "firefox") await page.evaluate(() => Object.defineProperty(HTMLInputElement.prototype, "oncancel", { configurable: true, set() {} }));
  const [chooser] = await Promise.all([page.waitForEvent("filechooser"), press.click()]);
  await chooser.setFiles({ name: "choir.png", mimeType: "image/png", buffer: png });
};
const photo = (page) => page.locator(".adminphoto img:visible");
// opens: the photo that's showing really is one.
const opens = (page, img) => until("the photo opens", () => img.evaluate((i) => i.naturalWidth), (w) => w > 0);
const again = (page) => page.evaluate(async () => (await import("/static/adminway.js")).adminFrame({ type: "report_filed" })); // something happens, so the page reads again
const spaceKey = (page) => page.evaluate(async () => (await import("/static/shellstate.js")).instanceKeyB64);
const MADE = "Done. A new key has been made, and names will come back as people open Eleven.";
const startAgain = async (page, line) => {
  await page.evaluate(() => { location.hash = "#admin/server/repair"; });
  await button(page, "Start with a new key…").click();
  await button(page, "Start with a new key").last().click();
  await told(page, line);
  await page.evaluate(() => { location.hash = "#admin/profile"; });
};
const key = (page) => page.evaluate(() => localStorage.getItem("lchat_branding_b"));

// The cases share one space, and this is the space's own, so they take turns.
let turn = Promise.resolve();
const alone = (f) => () => (turn = turn.catch(() => {}).then(f));
// two: the same admin in two browsers, A and B, both on Name and photo.
async function two({ sealed } = {}) {
  sql("DELETE FROM instance_avatar");
  for (const k of ["branding_sealed", "branding_blob", "branding_salt", "branding_key_sealed", ...READABLE]) put(k, "");
  put("group_name", "Harbour Choir");
  put("admin_email", "hello@choir.example");
  const who = await member(), open = async () => {
    const b = await browse(who, { at: "#admin/profile", serviceWorkers: "block" });
    await until("there", () => field(b.page, "Name").isVisible());
    return b;
  };
  const a = await open();
  if (sealed) await flip(a.page);
  const b = await open();
  // stored: what's there for somebody who has only just opened the space.
  const stored = async () => {
    const { page, ctx } = await open();
    const got = await page.evaluate(async () => (await import("/static/apps.js")).setupBridge().groupInfo());
    await ctx.close();
    return got;
  };
  return { a, b, A: a.page, B: b.page, stored };
}
const unreadable = () => READABLE.forEach((k) => assert.equal(config(k), "", k + " isn't readable"));

const cases = {
  "both edits are kept": alone(async () => {
    const { A, B, stored } = await two({ sealed: true });
    await save(A, "Name", "Renamed by A");
    await save(B, "Description", "Written by B");
    await until("B has the name too", () => field(B, "Name").inputValue(), (v) => v === "Renamed by A");
    await choose(B, button(B, "Upload photo"));
    await told(B, "Photo saved.");
    await save(A, "Name", "Aoife", 1);
    const got = await stored();
    assert.deepEqual([got.name, got.description, got.contact, got.email, got.avatar, got.sealed], ["Renamed by A", "Written by B", "Aoife", "hello@choir.example", true, true]);
    unreadable();
  }),
  "even in the moment between reading and saving": alone(async () => {
    const { A, B, stored } = await two({ sealed: true });
    let first = true;
    await B.route("**/branding/seal", async (r) => {
      if (first) { first = false; await save(A, "Name", "Just in time"); }
      await r.continue();
    });
    await save(B, "Description", "Written by B");
    const got = await stored();
    assert.deepEqual([got.name, got.description], ["Just in time", "Written by B"]);
    // Unsealing, too, hands over what's there and not what was read.
    first = true;
    await B.route("**/branding/unseal", async (r) => {
      if (first) { first = false; await save(A, "Name", "And again"); }
      await r.continue();
    });
    await flip(B);
    assert.deepEqual(["group_name", "group_description", "branding_sealed"].map(config), ["And again", "Written by B", ""]);
  }),
  "unsealed elsewhere": alone(async () => {
    const { A, B } = await two({ sealed: true });
    await flip(A);
    await save(B, "Description", "Written by B");
    assert.deepEqual(["branding_sealed", "group_name", "group_description", "admin_email"].map(config), ["", "Harbour Choir", "Written by B", "hello@choir.example"]);
    await until("the switch says so", () => seal(B).isChecked(), (on) => !on);
    await choose(B, button(B, "Upload photo"));
    await told(B, "Photo saved.");
    await opens(B, photo(B));
    assert.equal(await key(B), null, "a key to nothing isn't kept");
  }),
  "sealed elsewhere": alone(async () => {
    const { A, B, stored } = await two();
    await flip(A);
    await again(B);
    await until("the switch says so", () => seal(B).isChecked());
    assert.equal(await field(B, "Name").inputValue(), "Harbour Choir", "opened here, not blank");
    await save(B, "Description", "Written by B");
    await choose(B, button(B, "Upload photo"));
    await told(B, "Photo saved.");
    await opens(B, photo(B));
    unreadable();
    const got = await stored();
    assert.deepEqual([got.name, got.description, got.email, got.sealed], ["Harbour Choir", "Written by B", "hello@choir.example", true]);
  }),
  "sealed elsewhere, and B hasn't heard": alone(async () => {
    const { A, B, stored } = await two();
    await flip(A);
    await save(B, "Name", "Renamed by B");
    unreadable();
    assert.equal((await stored()).name, "Renamed by B");
    // B can undo it, though B didn't do it.
    await flip(B);
    assert.deepEqual(["branding_sealed", "group_name"].map(config), ["", "Renamed by B"]);
  }),
  "unsealed and sealed again elsewhere": alone(async () => {
    const { A, B, stored } = await two({ sealed: true }), old = await key(B);
    await flip(A);
    await flip(A);
    const now = await key(A);
    assert.notEqual(now, old, "a new key each time");
    await save(B, "Description", "Written by B");
    assert.equal(await key(B), now, "B has moved to it");
    assert.equal(await key(A), now);
    const got = await stored(); // opened with the space's own copy of the key
    assert.deepEqual([got.name, got.description], ["Harbour Choir", "Written by B"]);
    // A link made since still opens it, and so does one B makes now.
    const kept = await A.evaluate(async (b) => {
      const g = await (await fetch("/api/group?token=" + JSON.parse(localStorage.getItem("lchat_session")).token)).json(), c = await import("/static/crypto.js");
      return c.decrypt(await c.deriveBrandingKey(b, g.branding_salt), g.branding_blob);
    }, now);
    assert.equal(kept.description, "Written by B");
    assert.equal(await B.evaluate(async () => (await import("/static/shellstate.js")).brandingB), now);
  }),
  "what can't be opened isn't written over": alone(async () => {
    const { A, B } = await two({ sealed: true });
    put("branding_blob", "not something any key opens");
    put("branding_key_sealed", "nor this");
    await field(B, "Description").fill("Written by B");
    await button(B, "Save").click();
    await told(B, FAILED);
    await choose(B, button(B, "Upload photo"));
    await told(B, FAILED);
    await seal(B).click();
    await told(B, FAILED);
    assert.equal(await seal(B).isChecked(), true);
    assert.deepEqual(["branding_blob", "branding_sealed", "group_description"].map(config), ["not something any key opens", "1", ""]);
    await again(A);
    await until("no name that isn't its own", () => field(A, "Name").inputValue(), (v) => v === "");
  }),
  "when the space can't be asked, nothing is changed": alone(async () => {
    const { B } = await two();
    put("admin_name", "Aoife");
    await B.route("**/api/group?*", (r) => r.fulfill({ status: 500, json: { error: "db error" } }));
    await field(B, "Name").fill("Renamed by B");
    await button(B, "Save").click();
    await told(B, FAILED);
    assert.deepEqual(["group_name", "admin_name", "admin_email"].map(config), ["Harbour Choir", "Aoife", "hello@choir.example"]);
    await B.unroute("**/api/group?*");
    await button(B, "Save").click();
    await told(B, "Saved.");
    assert.deepEqual(["group_name", "admin_name", "admin_email"].map(config), ["Renamed by B", "Aoife", "hello@choir.example"]);
  }),
  "a photo replaced elsewhere is shown, and a removed one takes its description": alone(async () => {
    const { A, B, stored } = await two({ sealed: true });
    await choose(A, button(A, "Upload photo"));
    await told(A, "Photo saved.");
    await again(B);
    await opens(B, photo(B));
    const before = await photo(B).getAttribute("src");
    await sleep(1100); // when it was changed is kept in seconds
    await choose(A, button(A, "Change photo"));
    await told(A, "Photo saved.");
    await again(B);
    await until("the new one", () => photo(B).getAttribute("src"), (src) => src !== before);
    await opens(B, photo(B));
    await button(A, "Describe it").click();
    await A.keyboard.type("Twenty people in red scarves");
    await A.keyboard.press("Enter");
    await told(A, "Saved.");
    await button(A, "Remove").click();
    await told(A, "Photo removed.");
    const got = await stored();
    assert.deepEqual([got.avatar, got.avatarAlt, got.name], [false, "", "Harbour Choir"]);
  }),
  "the old panel": alone(async () => {
    const { a, A, B, stored } = await two(), panel = await embedded(a, "#admin/profile");
    const group = (title) => panel.locator(".admin-group", { has: panel.locator("h2", { hasText: title }) });
    const space = group("This space"), about = space.locator("textarea"), say = (g, words) => until("says " + words, () => g.innerText(), (t) => t.includes(words));
    await until("filled in", () => space.locator("input[type=text]").inputValue(), (v) => v === "Harbour Choir");
    // The panel can be drawn again while it's still starting, which empties it.
    const write = async (words, read) => until("saved", async () => {
      await about.fill(words);
      await space.locator("button", { hasText: "Save" }).click();
      await sleep(300);
      return read();
    }, (v) => v === words);
    await write("From the panel", () => config("group_description"));
    await flip(B); // sealed under it
    await write("From the panel again", async () => (await stored()).description);
    unreadable();
    const pic = panel.locator(".admin-group", { has: panel.locator("img") }).last();
    await choose(panel, pic.locator("button", { hasText: "Upload" }));
    await say(pic, "Photo saved.");
    await opens(panel, pic.locator("img"));
    const privacy = group("Privacy");
    await privacy.locator("input[type=checkbox]").evaluate((el) => { if (!el.checked) { el.checked = true; } el.click(); });
    await say(privacy, "Unsealed.");
    assert.deepEqual(["branding_sealed", "group_name", "group_description"].map(config), ["", "Harbour Choir", "From the panel again"]);
    await again(A);
    await until("A has it too", () => field(A, "Description").inputValue(), (v) => v === "From the panel again");
  }),
  "the setup conversation": alone(async () => {
    const { a, A, B, stored } = await two();
    const verb = (name, ...args) => A.evaluate(async ([n, more]) => (await import("/static/apps.js")).setupBridge()[n](...more), [name, args]);
    // A photo sent in the chat, as the conversation asks for one.
    const adopt = (alt) => A.evaluate(async ([thread, bytes, words]) => {
      const c = await import("/static/crypto.js"), s = await import("/static/shellstate.js"), { setupBridge } = await import("/static/apps.js");
      const r = await fetch(`/api/upload?token=${s.session.token}&thread=${thread}`, { method: "POST", body: await c.encryptBytes(s.threadKeys[thread], Uint8Array.from(atob(bytes), (x) => x.charCodeAt(0))) });
      return setupBridge().adoptServerPhoto(thread, { id: (await r.json()).id, type: "image/png" }, words);
    }, [a.thread, png.toString("base64"), alt]);
    assert.equal(await verb("setGroupName", "Named in setup"), "ok");
    assert.equal(await verb("setContactEmail", "setup@choir.example"), "ok");
    assert.equal(await verb("setContactEmail", "nonsense"), "invalid");
    assert.equal(await verb("setGroupName", " "), "invalid");
    assert.equal(await adopt("A harbour"), true);
    assert.deepEqual(["group_name", "admin_email", "server_avatar_alt"].map(config), ["Named in setup", "setup@choir.example", "A harbour"]);
    await flip(B);
    assert.equal(await verb("setGroupName", "Named again"), "ok");
    assert.equal(await verb("setContactEmail", "again@choir.example"), "ok");
    assert.equal(await verb("setGroupName", " "), "invalid");
    assert.equal(await adopt("A boathouse"), true);
    unreadable();
    const got = await stored();
    assert.deepEqual([got.name, got.email, got.avatarAlt, got.avatar], ["Named again", "again@choir.example", "A boathouse", true]);
  }),
  "a new key: whoever joins after that can open the name and photo": alone(async () => {
    const { a, A, B } = await two({ sealed: true });
    await choose(A, button(A, "Upload photo"));
    await told(A, "Photo saved.");
    const before = await spaceKey(A), was = config("branding_blob");
    await startAgain(A, MADE);
    const made = await spaceKey(A);
    assert.notEqual(made, before);
    assert.notEqual(config("branding_blob"), was, "saved again");
    const shown = async (who) => until("the name", () => who.page.evaluate(async () => {
      const m = await import("/static/sealedbranding.js"), { branding } = await m.readBranding();
      const url = await m.brandingPhotoURL(), img = new Image();
      img.src = url;
      await img.decode();
      return `${branding.name}, ${branding.description}, ${img.naturalWidth}`;
    }), (v) => !v.includes("rror"));
    const joins = async () => browse(await member({ role: "member", knows: [a], keyless: true }), { serviceWorkers: "block", name: "Dara" });
    const dara = await joins();
    await until("the key, from A", () => spaceKey(dara.page), (k) => k === made);
    assert.match(await shown(dara), /^Harbour Choir, .*, 1$/);
    unreadable();
    // A's own name is back for them, under the new key.
    assert.equal(await dara.page.evaluate(async (id) => (await import("/static/shellstate.js")).roster.find((e) => e.user_id === id).label, a.id), "Sam");
    // Another page that was open has it too. One that hadn't heard (asleep, say)
    // neither locks what it saves with the old one nor gives that to anybody.
    await until("B has it", () => spaceKey(B), (k) => k === made);
    await B.evaluate(async (b64) => (await import("/static/shellstate.js")).setInstanceKey(await (await import("/static/crypto.js")).importKey(b64), b64), before);
    await save(B, "Description", "Written by B");
    const finn = await joins();
    await until("the key, from A", () => spaceKey(finn.page), (k) => k === made);
    assert.match(await shown(finn), /^Harbour Choir, Written by B, 1$/);
    assert.deepEqual(a.errors, []);
  }),
  "a new key made by somebody who can't open the name leaves it as it is": alone(async () => {
    const { a, A } = await two({ sealed: true }), kept = () => ["branding_blob", "branding_salt", "branding_key_sealed", "branding_sealed"].map(config), was = kept();
    const other = await browse(await member({ keyless: true }), { at: "#admin/server/repair", serviceWorkers: "block", name: "Ciara" });
    assert.equal(await spaceKey(other.page), null);
    assert.equal(await key(other.page), null);
    await startAgain(other.page, MADE);
    assert.ok(await spaceKey(other.page));
    assert.deepEqual(kept(), was);
    assert.equal(await key(other.page), null);
    unreadable();
    assert.deepEqual(other.errors, []);
    // Nor is it lost: A's browser still has its own copy.
    await A.reload();
    await until("the name", () => field(A, "Name").inputValue(), (v) => v === "Harbour Choir");
    assert.equal(await key(A), await key(a.page));
  }),
  "a new key that couldn't be made": alone(async () => {
    const { a, A, stored } = await two({ sealed: true }), was = config("branding_blob");
    await A.route("**/api/instance-key", (r) => (r.request().method() === "POST" ? r.abort() : r.continue()));
    await startAgain(A, "Done. A new key will be made the next time someone opens this space.");
    assert.equal(await spaceKey(A), null, "not one that only this page has");
    assert.equal(config("branding_blob"), was);
    await A.unroute("**/api/instance-key");
    await startAgain(A, MADE); // and pressing it again does the rest
    assert.notEqual(config("branding_blob"), was);
    assert.equal((await stored()).name, "Harbour Choir");
    assert.deepEqual(a.errors, []);
  }),
};

await run(cases);
