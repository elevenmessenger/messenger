// 🤖 A press in Admin while the page is being drawn again. Anything happening in
// the space has it drawn again, at any moment, and a row that's replaced between
// the press and the release never gets the click.
//
//   go build -o /tmp/lchat ./cmd/lchat && node test/admin-press.browser.mjs /tmp/lchat
import assert from "node:assert/strict";
import { ADMIN, at, ENGINE, focused, hash, member, name, person, post, report, run, sleep, sql, until } from "./adminbrowser.mjs";
import * as C from "../web/static/crypto.js";

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });

// among: an admin on the list of people, with somebody to press. again: the
// page is read again, and there's something new in it.
async function among(called, opts) {
  const who = await name(await member({ role: "member" }), called);
  const { page } = await person({ at: "#admin/people", ...opts });
  // Only them, so the other cases' people can't move the row.
  await page.locator(".adminsearch:visible").fill(called);
  await until("they're listed", () => row(page, "").count(), (n) => n === 1);
  // The page is drawn while the picture for loading still covers it.
  await row(page, called).click({ trial: true });
  let n = 0;
  const again = async () => {
    const tag = `${called} ${"I".repeat(++n)}`;
    await name(who, tag);
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
    await sleep(600);
    return tag;
  };
  const middle = async (l) => { const b = await l.boundingBox(); return [b.x + b.width / 2, b.y + b.height / 2]; };
  return { page, who, again, middle, over: async (l) => page.mouse.move(...await middle(l)) };
}

const cases = {
  "with a mouse": async () => {
    const { page, who, again, over } = await among("Marta Quill");
    await over(row(page, "Marta Quill"));
    await page.mouse.down();
    const now = await again();
    await page.mouse.up();
    await until("their page", () => hash(page), (h) => h === "#admin/people/" + who.id);
    await at(page, now); // and what's new is there after all
  },
  "with a finger": async () => {
    if (ENGINE !== "chromium") return; // only here can a touch be held
    const { page, who, again, middle } = await among("Nuala Reid", { hasTouch: true, size: { width: 390, height: 844 } });
    const cdp = await page.context().newCDPSession(page), [x, y] = await middle(row(page, "Nuala Reid"));
    await cdp.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x, y }] });
    await again();
    await cdp.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
    await until("their page", () => hash(page), (h) => h === "#admin/people/" + who.id);
  },
  "with the space bar, and the question stays": async () => {
    const { page, who, again } = await among("Oran Pike");
    await row(page, "Oran Pike").click();
    await at(page, "Oran Pike");
    await button(page, "Make an admin").focus();
    await page.keyboard.down(" ");
    // Something that changes this page's own buttons.
    await report(await member(), "again", { about: who });
    await sleep(600);
    assert.equal(await row(page, "Named in").count(), 0, "nothing moves under the press");
    await again();
    await page.keyboard.up(" ");
    await until("the question", () => focused(page), (t) => t === "Make Oran Pike an admin?");
    await sleep(700);
    assert.equal(await page.locator(".adminask h2").count(), 1, "what was waiting isn't drawn over it");
    await page.keyboard.press("Escape");
    await until("there now", () => row(page, "Named in 1 report").count());
  },
  "a switch, with the space bar": async () => {
    const { page } = await person({ at: "#admin/apps" });
    await at(page, "Apps and bots");
    const apps = page.locator('.adminpage [data-key="appsEnabled"]');
    await until("on", () => apps.isChecked());
    await apps.focus();
    await page.keyboard.down(" ");
    // Something new on this page: how many bots there are.
    const inv = await C.deriveInvite(C.randomSecret());
    await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash, label: "Sunny", agent: true }, ADMIN);
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
    await sleep(600);
    await page.keyboard.up(" ");
    await until("off", () => String(sql("SELECT value FROM config WHERE key='apps_enabled'")).trim(), (v) => v === "0");
    await until("and shown", () => apps.isChecked(), (on) => !on);
    await until("the bot too", () => row(page, "Bots").last().innerText(), (t) => t.includes("1"));
  },
  "released somewhere else": async () => {
    const { page, again, over } = await among("Petra Lund");
    await over(row(page, "Petra Lund"));
    await page.mouse.down();
    const now = await again();
    assert.equal(await row(page, now).count(), 0, "it waits");
    await page.mouse.move(900, -40); // above the window
    await page.mouse.up();
    await until("drawn", () => row(page, now).count());
    assert.equal(await hash(page), "#admin/people");
    const next = await again();
    assert.equal(await row(page, next).count(), 1, "and at once from then on");
  },
  "a release that's never heard of": async () => {
    const { page, again } = await among("Quentin Shaw");
    await page.evaluate(() => document.querySelector(".adminpage-main").dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, button: 0 })));
    const now = await again();
    assert.equal(await row(page, now).count(), 0, "it waits");
    await until("drawn by itself", () => row(page, now).count());
    const next = await again();
    assert.equal(await row(page, next).count(), 1, "and at once from then on");
  },
  "the other button doesn't hold anything": async () => {
    const { page, again, over } = await among("Rosa Vane");
    await over(row(page, "Rosa Vane"));
    await page.mouse.down({ button: "right" });
    assert.equal(await row(page, await again()).count(), 1);
    await page.mouse.up({ button: "right" });
  },
};

await run(cases);
