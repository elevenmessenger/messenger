// 🤖 remove-person.browser.mjs: an admin removing or banning someone from their
// profile card, or from the ⋮ menu of a chat with them, in a real browser
// against a real space. Run it as admin-page.browser.mjs says, when
// removeperson.js or the card changes.
import assert from "node:assert/strict";
import { browse, focused, member, name, person, run, sql, until } from "./adminbrowser.mjs";

const here = (who) => String(sql(`SELECT count(*) FROM users WHERE id='${who.id}'`)).trim() === "1";
const sheets = (page, n) => until(n + " sheets", () => page.locator(".sheet").count(), (c) => c === n);
const top = (page) => page.locator(".sheet").last();
const press = (page, words) => top(page).getByRole("button", { name: words }).click();
// boss: an admin who shares a chat with someone called that, and their card.
async function boss(called, opts = {}) {
  const other = await name(await member({ role: "member" }), called);
  const who = await person({ name: "Aoife", knows: [other], serviceWorkers: "block", ...opts });
  who.other = other;
  who.card = async () => {
    await until("the card", async () => {
      if (!(await who.page.locator(".sheet").count())) await who.page.evaluate(async (id) => (await import("/static/lazysurfaces.js")).viewProfile(id), other.id);
      return top(who.page).getByText(called, { exact: true }).count();
    });
  };
  who.chat = async () => {
    await who.page.evaluate(async (id) => (await import("/static/lazysurfaces.js")).openOrCreateDM(id), other.id);
    return until("the chat", () => who.page.evaluate(async (id) => {
      const s = await import("/static/shellstate.js"), t = s.threads.find((t) => t.kind === "dm" && t.members.includes(id));
      return t && t.id === s.activeId && t.id;
    }, other.id));
  };
  return who;
}

const cases = {
  "from their card": async () => {
    const who = await boss("Finn Tarrow"), { page, other, errors } = who;
    await who.chat();
    await who.card();
    assert.match(await top(page).innerText(), /Remove from the space\s+They can come back with a new invite\.\s+Remove and ban\s+The key they use now won’t work on any invite\.$/);
    await press(page, "Remove from the space");
    await sheets(page, 2);
    await top(page).and(page.getByRole("dialog", { name: "Remove Finn Tarrow from this space? Their messages will be deleted too. This can’t be undone." })).waitFor();
    assert.equal(await focused(page), "Cancel", "a stray Enter removes nobody");
    await page.keyboard.press("Escape");
    await sheets(page, 1);
    assert.match(await focused(page), /^Remove from the space/, "back on the button, with the card still there");
    await press(page, "Remove from the space");
    await press(page, "Cancel");
    await sheets(page, 1);
    assert.ok(here(other));
    await press(page, "Remove from the space");
    await press(page, "Remove from the space");
    await sheets(page, 0);
    assert.ok(!here(other));
    await until("no chat with them", () => page.evaluate(async (id) => (await import("/static/shellstate.js")).threads.filter((t) => t.kind === "dm" && t.members.includes(id)).length, other.id), (n) => n === 0);
    assert.deepEqual(errors, []);
  },
  "banning from their card": async () => {
    const who = await boss("Ivo Lark"), { page, other } = who;
    await who.card();
    await press(page, "Remove and ban");
    await top(page).and(page.getByRole("dialog", { name: "Remove and ban Ivo Lark? Their messages will be deleted too, and the key they use now won’t work on any invite. They could still come back as a new person, if someone invites them. This can’t be undone." })).waitFor();
    await press(page, "Remove and ban");
    await sheets(page, 0);
    assert.ok(!here(other));
    assert.equal(String(sql(`SELECT count(*) FROM audit_log WHERE action='member.banned' AND subject_id='${other.id}'`)).trim(), "1");
  },
  "someone who pays": async () => {
    const who = await boss("Wren Dale"), { page, other, errors } = who, said = "Their payments for access levels stop straight away. Nothing is refunded automatically.";
    await who.card();
    await press(page, "Remove from the space");
    await sheets(page, 2);
    assert.ok(!(await top(page).innerText()).includes("payments"), "nothing about it for someone who doesn't");
    await press(page, "Cancel");
    // They start paying while the page is open, for a level that isn't on sale any more.
    sql(`INSERT INTO tiers(id,name,created_at) VALUES('lvl-w','Reeds',1); INSERT INTO user_tiers(tier_id,user_id,created_at,status,ext_sub,ext_account) VALUES('lvl-w','${other.id}',1,'active','sub_w','acct_w');`);
    for (const [what, name] of [["Remove from the space", `Remove Wren Dale from this space? Their messages will be deleted too. ${said} This can’t be undone.`], ["Remove and ban", `Remove and ban Wren Dale? Their messages will be deleted too, and the key they use now won’t work on any invite. They could still come back as a new person, if someone invites them. ${said} This can’t be undone.`]]) {
      await press(page, what);
      await top(page).and(page.getByRole("dialog", { name })).waitFor();
      await press(page, "Cancel");
      await sheets(page, 1);
    }
    await press(page, "Remove from the space");
    await press(page, "Remove from the space");
    await sheets(page, 0);
    assert.equal(String(sql("SELECT account || ' ' || guessed FROM ending_subs WHERE ext_sub='sub_w'")).trim(), "acct_w 0", "and it's on the list to end");
    assert.deepEqual(errors, []);
  },
  "from the chat's menu": async () => {
    const who = await boss("Orla Finch"), { page, other } = who;
    await who.chat();
    await page.locator("#thread-menu-btn").click();
    await page.locator("#thread-remove").click();
    await sheets(page, 1);
    await press(page, "Remove from the space");
    await sheets(page, 0);
    assert.ok(!here(other));
  },
  "it couldn't be done": async () => {
    const who = await boss("Mina Sorrel"), { page, other } = who;
    await who.card();
    for (const [what, path, words] of [["Remove from the space", "remove", "They couldn’t be removed. Try again."], ["Remove and ban", "ban", "They couldn’t be banned. Try again."]]) {
      let answer;
      const asked = new Promise((r) => (answer = r));
      let times = 0;
      await page.route("**/api/admin/users/*/" + path, async (r) => { times++; await asked; await r.abort().catch(() => {}); });
      await press(page, what);
      const go = top(page).getByRole("button", { name: what });
      await go.focus();
      await page.keyboard.press("Enter");
      await until("asked", () => times);
      // Nothing puts the sheet away, or asks twice, while it's being done.
      await page.keyboard.press("Enter");
      await page.keyboard.press("Escape");
      await page.mouse.click(5, 5);
      await press(page, "Cancel");
      await sheets(page, 2);
      await go.focus();
      answer();
      await until("told", () => top(page).getByRole("status").innerText(), (t) => t === words);
      assert.equal(times, 1);
      assert.match(await focused(page), new RegExp("^" + what), "the focus stays");
      await page.keyboard.press("Escape");
      await sheets(page, 1);
    }
    assert.ok(here(other));
  },
  "not for someone who isn't an admin": async () => {
    const who = await boss("Hugh Pell", { role: "member" }), { page } = who;
    await who.card();
    await top(page).getByRole("button", { name: "Block Hugh Pell" }).waitFor();
    assert.equal(await page.getByRole("button", { name: /^Remove/ }).count(), 0);
  },
};

async function pictures(folder) {
  const finn = await name(await member({ role: "member" }), "Finn"), host = await member({ knows: [finn] });
  for (const colorScheme of ["light", "dark"]) for (const [kind, size] of [["wide", { width: 1100, height: 900 }], ["phone", { width: 390, height: 844 }]]) {
    const { page } = await browse(host, { name: "Aoife", size, colorScheme, deviceScaleFactor: 2 });
    await until("the loading cover to go", () => page.locator("#app-loading").count(), (n) => n === 0);
    await page.evaluate(async (id) => (await import("/static/lazysurfaces.js")).viewProfile(id), finn.id);
    await until("the card", () => page.locator(".removeperson").count());
    await page.locator(".removeperson").scrollIntoViewIfNeeded();
    await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-card.png` });
    await press(page, "Remove and ban");
    await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-ask.png` });
  }
}

await run(cases, pictures);
