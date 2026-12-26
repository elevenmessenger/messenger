// 🤖 admin-people.browser.mjs: Admin's Overview and People in a real browser
// against a real space: the counts and the dot, everyone in the space, and what
// an admin can do on somebody's page. Run it as admin-page.browser.mjs says,
// when those pages or the server's list of people change.
import assert from "node:assert/strict";
import * as C from "../web/static/crypto.js";
import { ADMIN, SPACE, at, browse, closed, focused, hash, link, member, name, person, post, report, run, sleep, sql, until } from "./adminbrowser.mjs";

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const says = (page, words) => until("it says " + words, () => page.locator(".adminpage-main").innerText(), (t) => t.includes(words));
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const gone = (page, words) => until(words + " to go", () => row(page, words).count(), (n) => n === 0);
const db = (q) => String(sql(q)).trim();
// boss: an admin on a page of Admin's, with people they share no chat with.
async function boss(names, opts = {}) {
  const who = await person({ name: "Aoife", serviceWorkers: "block" }); // or WebKit's worker would answer in place of page.route
  who.others = await Promise.all(names.map(async (n) => name(await member({ role: "member" }), n)));
  await who.load(opts.at || "#admin/people");
  return who;
}
const dot = (who) => until("Admin's chat", () => who.page.evaluate(async () => {
  const s = await import("/static/shellstate.js"), id = Object.keys(s.threadApp).find((t) => s.threadApp[t] === "admin");
  return id && { id, lit: !!s.unread[id] };
}));
const lit = async (who, want, when = "") => { await sleep(300); await until(`the dot to be ${want} ${when}`, async () => (await dot(who)).lit, (l) => l === want); };
async function invite(who, more) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  return post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash, label: "", ...more }, who.token);
}

const cases = {
  "everyone's listed, and can be searched": async () => {
    const who = await boss(["Zadie Ashe", "Bertille Moss"]), { page, errors } = who;
    await at(page, "People");
    await until("both", async () => (await row(page, "Zadie Ashe").count()) + (await row(page, "Bertille Moss").count()), (n) => n === 2);
    const all = await page.locator(".adminpage-main .adminrow:visible").allInnerTexts();
    assert.match(all[0], /Aoife[\s\S]*You[\s\S]*Admin/, "me first");
    assert.ok(all.findIndex((t) => t.includes("Bertille")) < all.findIndex((t) => t.includes("Zadie")), "then by name");
    const search = page.locator(".adminsearch:visible");
    await search.fill("zadie");
    await gone(page, "Bertille Moss");
    assert.equal(await row(page, "Zadie Ashe").count(), 1);
    await search.fill("nobody at all");
    await says(page, "No one here has that name.");
    // Somebody new arriving leaves the search as it was.
    await search.fill("late");
    await name(await member({ role: "member" }), "Late Arrival");
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
    await until("the new one", () => row(page, "Late Arrival").count());
    assert.equal(await search.inputValue(), "late");
    assert.equal(await page.evaluate(() => document.activeElement.type), "search");
    assert.deepEqual(errors, []);
  },
  "making an admin, and undoing it": async () => {
    const who = await boss(["Dara Quill"]), { page, others: [dara] } = who;
    await row(page, "Dara Quill").click();
    await at(page, "Dara Quill");
    assert.equal(await hash(page), "#admin/people/" + dara.id);
    await button(page, "Make an admin").click();
    await until("the question", () => focused(page), (t) => t === "Make Dara Quill an admin?");
    await page.keyboard.press("Escape");
    await until("back on the button", () => focused(page), (t) => t.startsWith("Make an admin"));
    assert.equal(await page.locator(".adminpage").count(), 1, "Escape closed the question, not the page");
    await button(page, "Make an admin").click();
    // Something else happening in the space leaves the question where it is.
    await report(who, "meanwhile");
    await sleep(800);
    assert.equal(await page.locator(".adminask h2").innerText(), "Make Dara Quill an admin?");
    await button(page, "Make an admin").click();
    await until("told", () => focused(page), (t) => t === "Dara Quill is an admin now.");
    assert.equal(db(`SELECT role FROM users WHERE id='${dara.id}'`), "admin");
    await button(page, "Remove as an admin").click();
    await button(page, "Remove as an admin").click();
    await until("told", () => focused(page), (t) => t === "Dara Quill isn’t an admin any more.");
    assert.equal(db(`SELECT role FROM users WHERE id='${dara.id}'`), "member");
  },
  "stopping being one": async () => {
    await member(); // another admin, or it isn't offered
    const who = await boss([]), { page } = who;
    await row(page, "You").first().click();
    await at(page, "Aoife");
    assert.equal(await button(page, "Remove").count(), 0, "not yourself");
    assert.equal(await button(page, "Message").count(), 0);
    await button(page, "Stop being an admin").click();
    await button(page, "Stop being an admin").click();
    await until("told", () => page.locator(".adminpage").innerText(), (t) => t.includes("You’re not an admin of this space any more."));
  },
  "the only admin, and someone who's just become it": async () => {
    await member(); // another admin
    const who = await boss([]), { page } = who;
    // The other admins, left out of what this page is told.
    await page.route("**/api/admin/users", async (r) => {
      const res = await r.fetch(), body = await res.json();
      for (const u of body.users) if (u.id !== who.id) u.role = "member";
      await r.fulfill({ response: res, json: body }).catch(() => {}); // already let go of, below
    });
    await who.load("#admin/people/" + who.id);
    await says(page, "A space needs at least one admin. Make someone else an admin first.");
    assert.equal(await button(page, "Stop being an admin").count(), 0);
    // It was offered, and the space says no.
    await page.unroute("**/api/admin/users");
    await who.load("#admin/people/" + who.id);
    await page.route("**/api/admin/users/*/role", (r) => r.fulfill({ status: 409, json: { error: "last admin" } }));
    await button(page, "Stop being an admin").click();
    await button(page, "Stop being an admin").click();
    await until("told", () => focused(page), (t) => t.startsWith("A space needs at least one admin."));
  },
  "removing someone": async () => {
    const who = await boss(["Finn Tarrow"]), { page, others: [finn] } = who;
    await row(page, "Finn Tarrow").click();
    await button(page, "Remove from the space").click();
    await until("the question", () => focused(page), (t) => t.startsWith("Remove Finn Tarrow from this space?"));
    await button(page, "Cancel").click();
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${finn.id}'`), "1");
    await button(page, "Remove from the space").click();
    await button(page, "Remove from the space").click();
    await at(page, "People");
    await gone(page, "Finn Tarrow");
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${finn.id}'`), "0");
    // Back goes past the page of someone who isn't there any more.
    await page.goBack();
    await at(page, "People");
  },
  "removing and banning someone": async () => {
    const who = await boss(["Ivo Lark"]), { page, others: [ivo] } = who;
    await row(page, "Ivo Lark").click();
    await button(page, "Remove and ban").click();
    await until("the question", () => focused(page), (t) => t.startsWith("Remove and ban Ivo Lark?") && !t.includes("payments"));
    await button(page, "Cancel").click();
    // Now they pay for something, which stops.
    sql(`INSERT INTO tiers(id,name,created_at) VALUES('lvl-p','Reeds',1); INSERT INTO user_tiers(tier_id,user_id,created_at,status,ext_sub) VALUES('lvl-p','${ivo.id}',1,'active','sub_p');`);
    await who.load("#admin/people/" + ivo.id);
    await button(page, "Remove and ban").click();
    await until("the question", () => focused(page), (t) => t.includes("Their payments for access levels stop straight away. Nothing is refunded automatically."));
    await button(page, "Remove and ban").click();
    await at(page, "People");
    await gone(page, "Ivo Lark");
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${ivo.id}'`), "0");
    assert.equal(db(`SELECT count(*) FROM audit_log WHERE action='member.banned' AND subject_id='${ivo.id}'`), "1");
  },
  "it couldn't be done": async () => {
    const who = await boss(["Orla Finch"]), { page } = who;
    await row(page, "Orla Finch").click();
    await page.route("**/api/admin/users/*/role", (r) => r.abort());
    await button(page, "Make an admin").click();
    await button(page, "Make an admin").click();
    await until("told", () => focused(page), (t) => t === "That couldn’t be changed. Try again.");
    assert.equal(await button(page, "Make an admin").count(), 1, "and can be tried again");
    for (const [what, path, words] of [["Remove from the space", "remove", "They couldn’t be removed. Try again."], ["Remove and ban", "ban", "They couldn’t be banned. Try again."]]) {
      await page.route("**/api/admin/users/*/" + path, (r) => r.abort());
      await button(page, what).click();
      await button(page, what).click();
      await until("told", () => focused(page), (t) => t === words);
    }
    const { user_id } = await invite(who);
    await who.load("#admin/people/" + user_id);
    await button(page, "Cancel this invite").click();
    await button(page, "Cancel this invite").click();
    await until("told", () => focused(page), (t) => t === "The invite couldn’t be cancelled. Try again.");
  },
  "an invite nobody has used": async () => {
    const who = await boss([]), { page } = who;
    const { user_id } = await invite(who, { grants_admin: true });
    assert.ok(user_id, "an invite");
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
    await until("it's listed", () => page.locator(`.adminrow[data-key="#admin/people/${user_id}"]`).count());
    await page.locator(`.adminrow[data-key="#admin/people/${user_id}"]`).click();
    await at(page, "Pending invite");
    await says(page, "Invited today. Hasn’t joined yet. They’ll be an admin when they join.");
    await button(page, "Resend link").click();
    await until("the link", () => page.locator(".sheet h2", { hasText: "Invite" }).isVisible());
    assert.equal(await page.locator(".sheet canvas").count(), 1);
    assert.equal(db(`SELECT group_concat(grants_admin) FROM key_invites WHERE user_id='${user_id}'`), "1,1", "the new link makes an admin too");
    await page.keyboard.press("Escape");
    await until("back on the button", () => focused(page), (t) => t === "Resend link");
    await button(page, "Cancel this invite").click();
    await button(page, "Keep it").click();
    await button(page, "Cancel this invite").click();
    await button(page, "Cancel this invite").click();
    await at(page, "People");
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${user_id}'`), "0");
  },
  "messaging someone you share no chat with": async () => {
    const who = await boss(["Mina Sorrel"]), { page } = who;
    await row(page, "Mina Sorrel").click();
    await button(page, "Message").waitFor();
    // The member list, which she isn't in, is read again as it's pressed.
    await page.evaluate(async () => {
      const { verbs } = await import("/static/shellverbs.js");
      const read = verbs.loadRoster();
      [...document.querySelectorAll(".adminpage-main button")].find((b) => b.textContent === "Message").click();
      await read;
      (await import("/static/shellstate.js")).setRoster((await import("/static/shellstate.js")).roster.filter((e) => e.label !== "Mina Sorrel"));
    });
    await closed(page);
    await until("their chat", () => page.locator("#thread-list").getByText("Mina Sorrel").count());
  },
  "the counts and the dot": async () => {
    const who = await boss(["Tomas Wray"], { at: "#admin" }), { page, others: [tomas] } = who;
    await at(page, "Overview");
    const { id } = await dot(who);
    await report(who, "the first", { about: tomas });
    // The space says so once for a burst of reports, and the other cases send
    // some too, so this one is said here.
    await page.evaluate(async () => (await import("/static/adminway.js")).adminFrame({ type: "report_notice", n: 1 }));
    await lit(who, true);
    await until("the line about it", () => db(`SELECT count(*) FROM messages WHERE thread_id='${id}'`), (n) => n !== "0");
    await who.load("#admin");
    await lit(who, true, "after a reload"); // until it's been looked at
    const open = () => Number(db("SELECT count(*) FROM reports WHERE status='open'"));
    await until("the count", () => link(page, "Reports").innerText(), (t) => t.includes(String(open())));
    await until("what needs doing", () => row(page, "About").innerText(), (t) => /\d+ reports?/.test(t));
    assert.equal(await page.locator(".adminpage-main .adminrow", { hasText: "Tomas Wray" }).count() > 0, true, "joined lately");
    await row(page, "About").click();
    await at(page, "Reports");
    await lit(who, false, "once read");
    // One that arrives while it's being read doesn't light it.
    await report(who, "the second", { about: tomas });
    await until("it shows", () => link(page, "Reports").innerText(), (t) => t.includes(String(open())));
    await lit(who, false, "while reading");
    await sleep(500);
    await who.load("#admin/people/" + tomas.id); // and they stay read
    await lit(who, false, "after another");
    await at(page, "Tomas Wray");
    await row(page, "Named in 2 reports").click();
    await at(page, "Reports");
  },
  "a dot for someone asking to join isn't cleared by reading reports": async () => {
    const who = await boss([]), { page } = who;
    await dot(who);
    const frame = (f) => page.evaluate(async (f) => (await import("/static/adminway.js")).adminFrame(f), f);
    await frame({ type: "report_notice", n: 1 });
    await frame({ type: "join_requested" });
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadThreads());
    await link(page, "Reports").click();
    await lit(who, true);
    await link(page, "Invites and links").click();
    await lit(who, false);
  },
  "on a phone": async () => {
    const who = await person({ size: { width: 390, height: 844 }, name: "Aoife" }), { page } = who;
    const finn = await name(await member({ role: "member" }), "Fionnuala Ashworth-Delacroix of the Lower Harbour");
    await report(who, "again", { about: finn });
    await who.load("#admin");
    await at(page, "Admin");
    await until("what needs doing", () => page.locator(".adminpage-needs .adminrow:visible").count());
    await link(page, "People").click();
    await at(page, "People");
    await row(page, "Fionnuala").click();
    await at(page, finn.name);
    const wide = await page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });
    assert.equal(wide, 0, "fits");
    await page.locator(".adminpage-up").click();
    await at(page, "People");
    await page.locator(".adminpage-up").click();
    await at(page, "Admin");
  },
  "they couldn't be read": async () => {
    const who = await person({ serviceWorkers: "block" }), { page } = who;
    // No answer until "Try again" is pressed. The other cases have this page read
    // again too, which would take the button away first.
    let back = false;
    await page.exposeFunction("__back", () => { back = true; });
    await page.route("**/api/admin/users", (r) => (back ? r.continue() : r.abort()));
    await who.load("#admin/people");
    await says(page, "This page couldn’t be loaded.");
    await button(page, "Try again").evaluate((b) => window.__back().then(() => b.click()));
    await until("everyone", () => row(page, "You").count());
    // One that fails later leaves them there.
    back = false;
    await page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
    await sleep(500);
    assert.equal(await row(page, "You").count(), 1);
  },
};

// pictures: a small choir, as its admin sees it.
async function pictures(folder) {
  const host = await person({ name: "Aoife" }), { page: first } = host;
  await first.evaluate(async () => (await import("/static/apps.js")).setupBridge().saveSpace({ name: "Harbour Choir", email: "hello@harbourchoir.example", description: "Tuesdays at 7. New voices always welcome." }));
  const people = {};
  for (const n of ["Ben", "Ciara", "Dara", "Finn", "Grace", "Hassan", "Ines"]) people[n] = await name(await member({ role: n === "Ben" ? "admin" : "member" }), n);
  const back = (n, days) => { const at = Math.floor(Date.now() / 1000) - days * 86400; sql(`UPDATE users SET created_at=${at} WHERE id='${people[n].id}'; UPDATE event_journal SET ts=${at} WHERE kind='join' AND thread_id='${people[n].id}'`); };
  back("Ben", 200); back("Ciara", 120); back("Dara", 90); back("Finn", 60); back("Grace", 5); back("Hassan", 1);
  sql(`UPDATE users SET invited_by='${people.Ben.id}' WHERE id IN ('${people.Hassan.id}','${people.Finn.id}')`);
  sql(`UPDATE users SET invited_by='${host.id}' WHERE id='${people.Grace.id}'`);
  await report(host, "Third time this week.", { from: people.Dara, about: people.Finn });
  await report(host, "It's happening again.", { from: people.Ciara, about: people.Finn });
  const { user_id } = await invite(host);
  sql(`UPDATE users SET created_at=created_at-3*86400 WHERE id='${user_id}'`);
  await name({ id: user_id }, "Jonas");
  const looks = ["light", "dark"].flatMap((colorScheme) => [["wide", { width: 1280, height: 860 }], ["phone", { width: 390, height: 844 }]].map(([kind, size]) => [kind, size, colorScheme]));
  await Promise.all(looks.map(async ([kind, size, colorScheme]) => {
    const { page, load } = await browse(host, { name: "Aoife", size, colorScheme, deviceScaleFactor: 2 });
    const shot = async (what) => { await sleep(700); await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-${what}.png` }); };
    const open = async (to) => { await load(to); await until("the loading cover to go", () => page.locator("#app-loading").count(), (n) => n === 0); };
    await open("#admin");
    await shot("overview");
    await open("#admin/people");
    await shot("people");
    await open("#admin/people/" + people.Finn.id);
    await until("Finn", () => button(page, "Make an admin").count());
    await shot("person");
    await button(page, "Make an admin").click();
    await shot("make-admin");
    await button(page, "Cancel").click();
    await button(page, "Remove and ban").click();
    await shot("ban");
    await open("#admin/people/" + people.Ben.id);
    await until("Ben", () => button(page, "Remove as an admin").count());
    await shot("an-admin");
    await open("#admin/people/" + user_id);
    await until("the invite", () => button(page, "Resend link").count());
    await shot("invited");
  }));
}

await run(cases, pictures);
