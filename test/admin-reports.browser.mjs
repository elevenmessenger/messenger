// 🤖 admin-reports.browser.mjs: Admin's Reports in a real browser against a real
// space: the list, a report's page and everything that can be done from it, and
// what admins have done. Run it as admin-page.browser.mjs says, when those
// pages, what the server says about reports, or adminask.js change.
import assert from "node:assert/strict";
import { at, browse, embedded, focused, hash, link, member, name, person, post, report, run, sleep, sql, until } from "./adminbrowser.mjs";

const row = (page, words) => page.locator(".adminpage-main .adminrow:visible", { hasText: words });
const button = (page, words) => page.locator(".adminpage-main button:visible", { hasText: words });
const tab = (page, words) => page.locator(".adminseg button", { hasText: words });
const says = (page, words) => until("it says " + words, () => page.locator(".adminpage-main").innerText(), (t) => t.includes(words));
const db = (q) => String(sql(q)).trim();
// "open", or "resolved" and what as.
const outcome = (id) => db(`SELECT status || ' ' || action FROM reports WHERE id='${id}'`);
const wide = (page) => page.evaluate(() => { const m = document.querySelector(".adminpage-main"); return m.scrollWidth - m.clientWidth; });

// filed: an admin, two people they know from Rota, and a report by one about
// the other, on screen. Their names are the case's own: the others' are listed.
async function filed(reported, words, opts = {}) {
  const [about, from] = await Promise.all([reported, reported + "'s neighbour"].map(async (n) => name(await member({ role: "member" }), n)));
  const who = await person({ name: "Aoife", knows: [about, from], serviceWorkers: "block", ...opts });
  const id = await report(who, words, { from, about, thread: who.thread, more: { evidence: [{ name: reported, text: "Cheap tickets\nmessage me" }], ...opts.more } });
  await who.load("#admin/reports/" + id);
  await at(who.page, reported + ": spam");
  return { ...who, about, from, report: id };
}

// What's in their chat with an admin, and what was written down about warning them.
const sent = (who) => db(`SELECT count(*) FROM messages WHERE thread_id IN (SELECT m.thread_id FROM thread_members m JOIN threads t ON t.id=m.thread_id WHERE t.kind='dm' AND m.user_id='${who.id}')`);
const noted = (who) => db(`SELECT count(*) FROM audit_log WHERE action='member.warned' AND subject_id='${who.id}'`);
const FAIL = "That couldn’t be done. Try again.", WARNED = "Closed by Aoife. A warning was sent.";
const only = (method, act) => (r) => (r.request().method() === method ? act(r) : r.continue());

const cases = {
  "the list, a report, and back": async () => {
    const { page, about, report: id, errors } = await filed("Finn Marsh", "Third time this week.");
    for (const words of ["From Finn Marsh's neighbour, in Rota. Today, ", "What Finn Marsh's neighbour said", "Third time this week.", "The message", "Finn Marsh: Cheap tickets\nmessage me", "What to do"]) await says(page, words);
    await page.locator(".adminpage-up").click();
    await at(page, "Reports");
    assert.equal(await hash(page), "#admin/reports");
    await until("the tab", () => tab(page, "Open").innerText(), (t) => t === "Open, " + db("SELECT count(*) FROM reports WHERE status='open'"));
    assert.equal(await tab(page, "Open").getAttribute("aria-pressed"), "true");
    assert.match(await row(page, "Finn Marsh: spam").innerText(), /From Finn Marsh's neighbour, in Rota\. Today, /);
    await row(page, "Finn Marsh: spam").click();
    await at(page, "Finn Marsh: spam");
    assert.equal(await focused(page), "Finn Marsh: spam");
    assert.equal(await link(page, "Reports").getAttribute("aria-current"), "page");
    await button(page, "Close, nothing needed").click();
    await until("closed", () => focused(page), (t) => t === "Closed by Aoife. Nothing was needed.");
    assert.equal(outcome(id), "resolved dismissed");
    assert.equal(await page.getByText("What to do").count(), 0);
    await page.goBack();
    await at(page, "Reports");
    await until("it to go", () => row(page, "Finn Marsh: spam").count(), (n) => n === 0);
    await tab(page, "Closed").focus(); // Safari doesn't, for a click
    await page.keyboard.press("Enter");
    assert.equal(await focused(page), "Closed");
    assert.match(await row(page, "Finn Marsh: spam").innerText(), /Closed by Aoife\. Nothing was needed\./);
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${about.id}'`), "1");
    assert.deepEqual(errors, []);
  },
  "a warning, and a new report arriving meanwhile": async () => {
    const who = await filed("Oona Pike", "again"), { page, report: id } = who, box = page.locator(".adminask textarea");
    await button(page, "Send Oona Pike a warning…").click();
    assert.match(await box.inputValue(), /^Someone reported how you’ve behaved here\./);
    assert.equal(await page.evaluate(() => document.activeElement.tagName), "TEXTAREA");
    await box.fill("Please stop.");
    await report(who, "the second");
    await sleep(1200);
    assert.equal(await box.inputValue(), "Please stop.");
    // Still there after a look at something else, and after "Cancel".
    await link(page, "Server").click();
    await at(page, "Server");
    await page.goBack();
    await at(page, "Oona Pike: spam");
    await button(page, "Send Oona Pike a warning…").click();
    assert.equal(await box.inputValue(), "Please stop.");
    await button(page, "Cancel").click();
    assert.equal(await focused(page), "Send Oona Pike a warning…");
    await button(page, "Send Oona Pike a warning…").click();
    await button(page, "Send the warning").click();
    await until("closed", () => focused(page), (t) => t === "Closed by Aoife. A warning was sent.");
    assert.equal(outcome(id), "resolved warned");
    assert.equal(db(`SELECT count(*) FROM audit_log WHERE action='member.warned' AND subject_id='${who.about.id}'`), "1");
  },
  "when the warning went but the report couldn't be closed, it isn't sent twice": async () => {
    const { page, about, report: id } = await filed("Pia Lund", "again");
    await page.route("**/resolve", (r) => r.abort());
    await button(page, "Send Pia Lund a warning…").click();
    await button(page, "Send the warning").click();
    await until("told", () => focused(page), (t) => t === FAIL);
    assert.equal(outcome(id), "open");
    await page.unroute("**/resolve");
    await button(page, "Send Pia Lund a warning…").click();
    await button(page, "Send the warning").click();
    await until("closed", () => focused(page), (t) => t === WARNED);
    assert.deepEqual([sent(about), noted(about)], ["1", "1"]);
  },
  "a warning that couldn't be sent is still there": async () => {
    const { page, about, report: id } = await filed("Remy Vale", "again"), box = page.locator(".adminask textarea");
    const problem = () => page.locator(".adminask-problem").innerText();
    await button(page, "Send Remy Vale a warning…").click();
    await box.fill("  ");
    await button(page, "Send the warning").click();
    await until("an empty one isn't sent", problem, (t) => t === FAIL);
    await box.fill("My own words.");
    // Refused, and then a connection that drops before it gets there.
    for (const no of [(r) => r.fulfill({ status: 403, json: { error: "conversation closed" } }), (r) => r.abort()]) {
      await page.route("**/api/messages?*", only("POST", no));
      await button(page, "Send the warning").click();
      await until("asked, and not sent", () => button(page, "Send the warning").isEnabled());
      assert.equal(await problem(), FAIL);
      assert.equal(await box.inputValue(), "My own words.");
      assert.deepEqual([outcome(id), sent(about), noted(about)], ["open", "0", "0"]);
      await page.unroute("**/api/messages?*");
    }
    await button(page, "Send the warning").click();
    await until("closed", () => focused(page), (t) => t === WARNED);
    assert.deepEqual([sent(about), noted(about)], ["1", "1"]);
  },
  "a warning that went, but wasn't written down, isn't sent twice": async () => {
    const { page, load, about, report: id } = await filed("Sol Kerr", "again"), box = page.locator(".adminask textarea");
    const again = async (words) => {
      await button(page, "Send Sol Kerr a warning…").click();
      await box.fill(words);
      await button(page, "Send the warning").click();
    };
    await page.route("**/api/admin/warn", (r) => r.abort());
    await again("The first words.");
    await until("told", () => page.locator(".adminask-problem").innerText(), (t) => t === FAIL);
    assert.deepEqual([outcome(id), sent(about), noted(about)], ["open", "1", "0"]);
    // Pressed again as it is, after a look elsewhere, and after a reload.
    await button(page, "Send the warning").click();
    await link(page, "Server").click();
    await page.goBack();
    await at(page, "Sol Kerr: spam");
    await again("Other words.");
    await until("told again", () => page.locator(".adminask-problem").innerText(), (t) => t === FAIL);
    await load("#admin/reports/" + id);
    await at(page, "Sol Kerr: spam"); // open before the route is lifted: a request still held when it goes may never be answered
    await page.unroute("**/api/admin/warn");
    await again("Other words still.");
    await until("closed", () => focused(page), (t) => t === WARNED);
    assert.deepEqual([outcome(id), sent(about), noted(about)], ["resolved warned", "1", "1"]);
  },
  "a warning nobody can say went, until the chat is read": async () => {
    const { page, about } = await filed("Tam Oake", "again"), problem = page.locator(".adminask-problem");
    await page.route("**/api/messages?*", only("POST", async (r) => { await r.fetch(); await r.abort(); })); // it got there, and the answer didn't get back
    await button(page, "Send Tam Oake a warning…").click();
    await button(page, "Send the warning").click();
    await until("told", () => problem.innerText(), (t) => t === FAIL);
    assert.deepEqual([sent(about), noted(about)], ["1", "0"]);
    await page.unroute("**/api/messages?*");
    await button(page, "Send the warning").click();
    await until("closed", () => focused(page), (t) => t === WARNED);
    assert.deepEqual([sent(about), noted(about)], ["1", "1"]);
  },
  "closed with nothing needed, after a warning that went": async () => {
    const { page, about, report: id } = await filed("Una Sharp", "again");
    await page.route("**/api/admin/warn", (r) => r.abort());
    await button(page, "Send Una Sharp a warning…").click();
    await button(page, "Send the warning").click();
    await until("told", () => page.locator(".adminask-problem").innerText(), (t) => t === FAIL);
    await button(page, "Cancel").click();
    await page.unroute("**/api/admin/warn");
    await button(page, "Close, nothing needed").click();
    await until("closed", () => focused(page), (t) => t === WARNED);
    assert.deepEqual([outcome(id), sent(about), noted(about)], ["resolved warned", "1", "1"]);
  },
  "the panel in Admin's chat and the apps doesn't send twice either": async () => {
    const who = await filed("Val Orr", "again"), { about, report: id } = who;
    // It hears nothing new: the other cases' reports would have it drawn again.
    await who.ctx.routeWebSocket(/./, () => {});
    const page = await embedded(who, "#admin/reports");
    const box = page.locator(".admin-report", { hasText: "Val Orr" }), send = box.getByText("Send warning to Val Orr");
    await box.getByText("Warn…").click();
    for (const [blocked, notes] of [["**/api/admin/warn", "0"], ["**/resolve", "1"]]) {
      await page.route(blocked, (r) => r.abort());
      await send.click();
      await until("asked", () => send.isEnabled());
      assert.deepEqual([outcome(id), sent(about), noted(about)], ["open", "1", notes]);
      await page.unroute(blocked);
    }
    await send.click();
    await until("closed", () => outcome(id), (o) => o === "resolved warned");
    assert.deepEqual([sent(about), noted(about)], ["1", "1"]);
  },
  "out of the chat it's about": async () => {
    const { page, about, thread, report: id } = await filed("Tove Reid", "again");
    await button(page, "Remove from Rota").click();
    await until("the question", () => focused(page), (t) => t === "Remove Tove Reid from Rota?");
    await page.keyboard.press("Escape");
    assert.equal(await focused(page), "Remove from Rota");
    await button(page, "Remove from Rota").click();
    await button(page, "Remove from Rota").click();
    await until("closed", () => focused(page), (t) => t === "Closed by Aoife. They were removed from the chat.");
    assert.equal(outcome(id), "resolved removed_thread");
    assert.equal(db(`SELECT count(*) FROM thread_members WHERE thread_id='${thread}' AND user_id='${about.id}'`), "0");
    assert.equal(db(`SELECT count(*) FROM users WHERE id='${about.id}'`), "1");
  },
  "an access level": async () => {
    const who = await filed("Uma Frost", "again"), { page, about, report: id } = who;
    assert.equal(await button(page, "Remove an access level…").count(), 0, "they have none");
    for (const [t, n] of [["lvl-a", "Altos"], ["lvl-b", "Basses"]]) sql(`INSERT INTO tiers(id,name,created_at) VALUES('${t}','${n}',1); INSERT INTO user_tiers(tier_id,user_id,created_at) VALUES('${t}','${about.id}',1);`);
    // They pay for one of the two, as the server says it to an admin.
    await page.route("**/api/tiers?**", async (r) => {
      const res = await r.fetch(), got = await res.json();
      for (const t of got.tiers) if (t.id === "lvl-a") t.paying = [about.id];
      await r.fulfill({ response: res, json: got });
    });
    await who.load("#admin/reports/" + id);
    await button(page, "Remove an access level…").click();
    const said = () => page.locator(".adminask").innerText().then((t) => t.includes("Any monthly or yearly payment they make for it stops straight away. Nothing is refunded automatically."));
    assert.ok(await said());
    await page.locator(".adminask select").selectOption({ label: "Basses" });
    assert.ok(!(await said()), "only for the one they pay for");
    await button(page, "Remove level from Uma Frost").click();
    await until("closed", () => focused(page), (t) => t === "Closed by Aoife. An access level was removed.");
    assert.equal(outcome(id), "resolved demoted");
    assert.equal(db(`SELECT group_concat(tier_id) FROM user_tiers WHERE user_id='${about.id}'`), "lvl-a");
  },
  "out of the space, and banned": async () => {
    for (const [called, press, question, line, action] of [
      ["Vera Holt", "Remove from the space", /^Remove Vera Holt from this space\?/, "Closed by Aoife. They were removed from the space.", "resolved removed_space"],
      ["Wim Stark", "Remove and ban", /^Remove and ban Wim Stark\?/, "Closed by Aoife. They were banned.", "resolved banned"],
    ]) {
      const who = await filed(called, "again"), { page, about, report: id } = who;
      await button(page, press).click();
      await until("the question", () => focused(page), (t) => question.test(t) && !t.includes("payments"));
      await button(page, "Cancel").click();
      sql(`INSERT INTO tiers(id,name,created_at) VALUES('lvl-${id}','Reeds',1); INSERT INTO user_tiers(tier_id,user_id,created_at,status,ext_sub) VALUES('lvl-${id}','${about.id}',1,'active','sub_${id}');`);
      await who.load("#admin/reports/" + id);
      await button(page, press).click();
      await until("the question", () => focused(page), (t) => question.test(t) && t.includes("Their payments for access levels stop straight away."));
      await button(page, press).click();
      await until("closed", () => focused(page), (t) => t === line);
      assert.equal(outcome(id), action);
      assert.equal(db(`SELECT count(*) FROM users WHERE id='${about.id}'`), "0");
      assert.equal(await page.getByText("again", { exact: true }).isVisible(), true, "what was sent is still there");
    }
  },
  "it's closed, even if the reading again after it fails": async () => {
    const { page, report: id } = await filed("Ada Croft", "again");
    let after = false;
    await page.route("**/resolve", async (r) => { after = true; await r.continue(); });
    await page.route("**/api/admin/reports", (r) => (after ? r.abort() : r.continue()));
    await button(page, "Close, nothing needed").click();
    await until("closed", () => focused(page), (t) => t === "Closed by Aoife. Nothing was needed.");
    await sleep(800);
    assert.equal(await focused(page), "Closed by Aoife. Nothing was needed.");
    assert.equal(outcome(id), "resolved dismissed");
    await page.locator(".adminpage-up").click();
    await at(page, "Reports");
    assert.equal(await row(page, "Ada Croft: spam").count(), 0);
    await tab(page, "Closed").click();
    assert.equal(await row(page, "Ada Croft: spam").count(), 1);
  },
  "it's closed, even if another reading starts meanwhile": async () => {
    const { page, report: id } = await filed("Bo Lind", "again");
    let after = 0, release;
    const second = new Promise((r) => { release = r; });
    await page.route("**/resolve", async (r) => { after = 1; await r.continue(); });
    await page.route("**/api/admin/reports", async (r) => {
      if (!after) return r.continue();
      if (after++ > 1) { release(); return r.abort(); } // the newer one gets nowhere
      await second;
      await r.continue();
    });
    await button(page, "Close, nothing needed").click();
    await until("reading again", () => after, (n) => n > 1);
    await page.evaluate(async () => (await import("/static/adminway.js")).adminRoleChecked());
    await until("and again", () => after, (n) => n > 2);
    await sleep(500);
    assert.equal(await focused(page), "Closed by Aoife. Nothing was needed.");
    assert.equal(await page.getByText("That couldn’t be done. Try again.").count(), 0);
    assert.equal(outcome(id), "resolved dismissed");
  },
  "what was done is what it's closed as, though the button has gone": async () => {
    for (const [called, press, yes, line, action] of [
      ["Cy Ward", "Remove from the space", "Remove from the space", "They were removed from the space.", "removed_space"],
      ["Di Moor", "Remove and ban", "Remove and ban", "They were banned.", "banned"],
      ["Ed Lowe", "Remove from Rota", "Remove from Rota", "They were removed from the chat.", "removed_thread"],
      ["Fay Birch", "Remove an access level…", "Remove level from Fay Birch", "An access level was removed.", "demoted"],
    ]) {
      const who = await filed(called, "again"), { page, about, report: id } = who;
      if (action === "demoted") {
        sql(`INSERT INTO tiers(id,name,created_at) VALUES('lvl-f','Tenors',1); INSERT INTO user_tiers(tier_id,user_id,created_at) VALUES('lvl-f','${about.id}',1);`);
        await who.load("#admin/reports/" + id);
        await at(page, called + ": spam");
      }
      await page.route("**/resolve", (r) => r.abort());
      await button(page, press).click();
      await button(page, yes).click();
      await until("told", () => focused(page), (t) => t === "That couldn’t be done. Try again.");
      await until("its button to go", () => button(page, press).count(), (n) => n === 0);
      assert.equal(outcome(id), "open");
      await page.unroute("**/resolve");
      // Still known after a look at the chats.
      await button(page, "Close, nothing needed").waitFor();
      await page.locator(".adminpage-chats").click();
      await page.goBack();
      await button(page, "Close, nothing needed").click();
      await until("closed", () => focused(page), (t) => t === "Closed by Aoife. " + line);
      assert.equal(outcome(id), "resolved " + action);
    }
  },
  "a second level, after closing the report failed": async () => {
    const who = await filed("Gil Hart", "again"), { page, about, report: id } = who, held = () => db(`SELECT count(*) FROM user_tiers WHERE user_id='${about.id}'`);
    for (const n of ["Reds", "Blues"]) sql(`INSERT INTO tiers(id,name,created_at) VALUES('lvl-${n}','${n}',1); INSERT INTO user_tiers(tier_id,user_id,created_at) VALUES('lvl-${n}','${about.id}',1);`);
    await who.load("#admin/reports/" + id);
    await at(page, "Gil Hart: spam");
    await page.route("**/resolve", (r) => r.abort());
    const off = async (n) => {
      await button(page, "Remove an access level…").click();
      await page.locator(".adminask select").selectOption({ label: n });
      await button(page, "Remove level from Gil Hart").click();
    };
    await off("Reds");
    await until("told", () => focused(page), (t) => t === "That couldn’t be done. Try again.");
    assert.equal(held(), "1");
    await page.unroute("**/resolve");
    await off("Blues");
    await until("closed", () => focused(page), (t) => t === "Closed by Aoife. An access level was removed.");
    assert.equal(held(), "0");
  },
  "about somebody who has gone, and one that can't be read": async () => {
    const who = await filed("Xan Bell", "again"), { page, about, report: id } = who;
    const old = await report(await member(), "not for this admin", { about, more: {} });
    await who.load("#admin/reports/" + old);
    await at(page, "Xan Bell");
    await says(page, "You can’t read this one. It was locked for the people who were admins when it was sent.");
    await says(page, "Named in 2 reports");
    assert.equal(await button(page, "Remove from Rota").count(), 0, "it isn't about a chat");
    await post(`/api/admin/users/${about.id}/remove`, { member: true }, who.token);
    await who.load("#admin/reports/" + id);
    await at(page, "A former member: spam");
    assert.deepEqual(await page.locator(".adminpage-main button.adminrow:visible").allInnerTexts(), ["Close, nothing needed"]);
  },
  "closed by another admin first": async () => {
    const who = await filed("Yves Dunn", "again"), { page, report: id } = who;
    const ben = await name(await member(), "Ben Hale");
    // This page hasn't heard: nothing else may read the list again before the press.
    await page.route("**/api/admin/reports", (r) => r.abort());
    await page.route("**/resolve", async (r) => { await page.unroute("**/api/admin/reports"); await r.continue(); });
    await post(`/api/admin/reports/${id}/resolve`, { action: "dismissed" }, ben.token);
    await button(page, "Close, nothing needed").click();
    await until("who did", () => focused(page), (t) => t === "Closed by Ben Hale. Nothing was needed.");
  },
  "one that isn't there": async () => {
    const { page } = await person({ at: "#admin/reports/never-was" });
    await until("the list", () => hash(page), (h) => h === "#admin/reports");
    await at(page, "Reports");
  },
  "the dot stays lit until the list is seen": async () => {
    const who = await filed("Zora Finch", "again"), { page } = who;
    const lit = () => page.evaluate(async () => { const s = await import("/static/shellstate.js"); return !!s.unread[Object.keys(s.threadApp).find((t) => s.threadApp[t] === "admin")]; });
    await until("Admin's chat", () => page.evaluate(async () => { const s = await import("/static/shellstate.js"); return Object.values(s.threadApp).includes("admin"); }));
    await page.evaluate(async () => (await import("/static/adminway.js")).adminFrame({ type: "report_notice", n: 1 }));
    assert.equal(await lit(), true, "reading one report isn't seeing the new one");
    await page.locator(".adminpage-up").click();
    await at(page, "Reports");
    await until("out", lit, (l) => !l);
  },
  "what admins have done": async () => {
    const who = await filed("Cleo Vance", "again"), { page, id, about, load } = who;
    await page.locator(".adminpage-up").click();
    await row(page, "What admins have done").click();
    await at(page, "What admins have done");
    assert.equal(await hash(page), "#admin/reports/log");
    const now = Math.floor(Date.now() / 1000);
    sql(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<130) INSERT INTO audit_log(ts,actor_id,action,subject_id) SELECT ${now}-200000,'${id}','invites.paused','' FROM n;`);
    sql(`INSERT INTO audit_log(ts,actor_id,action,subject_id) VALUES(${now},'${id}','member.warned','${about.id}')`);
    await load("#admin/reports/log");
    await until("the latest first", () => row(page, "Aoife warned Cleo Vance").count(), (n) => n === 1);
    assert.match(await row(page, "Aoife warned Cleo Vance").innerText(), /Today, /);
    // A page of them, and any the other cases have just added.
    const first = await page.locator(".adminpage-main .adminrow:visible").count();
    assert.ok(first >= 100 && first < 120, String(first));
    // Something else happens while they're on their way.
    let sent = false;
    await page.route(/api\/admin\/audit\?before=/, async (r) => {
      const answer = await r.fetch().catch(() => null);
      if (!sent) { sent = true; await report(who, "meanwhile"); await sleep(1500); }
      await (answer ? r.fulfill({ response: answer }) : r.abort()).catch(() => {});
    });
    await button(page, "Show older").focus();
    await page.keyboard.press("Enter");
    await until("more", () => page.locator(".adminpage-main .adminrow:visible").count(), (n) => n > 130);
    // No answer until "Try again" is pressed: the other cases have it read too.
    let pressed = false;
    await page.exposeFunction("__pressed", () => { pressed = true; });
    await page.route("**/api/admin/audit**", (r) => (pressed ? r.continue() : r.abort()));
    await load("#admin/reports/log");
    await says(page, "This page couldn’t be loaded. Check your connection and try again.");
    await button(page, "Try again").evaluate((b) => b.addEventListener("click", () => window.__pressed().then(() => b.click()), { once: true }));
    await button(page, "Try again").click();
    await until("there", () => row(page, "Aoife warned Cleo Vance").count(), (n) => n === 1);
  },
  "on a phone": async () => {
    const long = "Fionnuala Ashworth-Delacroix of the Lower Harbour";
    const { page } = await filed(long, "https://example.com/" + "a".repeat(200), { size: { width: 390, height: 844 } });
    assert.equal(await wide(page), 0, "the report fits");
    await button(page, `Send ${long} a warning…`).click();
    assert.equal(await wide(page), 0, "the warning fits");
    await page.locator(".adminpage-up").click();
    await at(page, "Reports");
    assert.equal(await wide(page), 0, "the list fits");
    await page.locator(".adminpage-up").click();
    await at(page, "Admin");
  },
};

async function pictures(folder) {
  const [finn, dara, elif, ben] = await Promise.all([["Finn"], ["Dara"], ["Elif"], ["Ben", "admin"]].map(async ([n, role = "member"]) => name(await member({ role }), n)));
  const aoife = await name(await member({ knows: [finn, dara, elif, ben] }), "Aoife");
  sql(`UPDATE users SET invited_by='${ben.id}' WHERE id='${finn.id}'`);
  const opts = { about: finn, thread: aoife.thread };
  const id = await report(aoife, "Third time this week.", { ...opts, from: dara, more: { evidence: [{ name: "Finn", text: "Cheap concert tickets, message me" }] } });
  await report(aoife, "He won’t leave it alone.", { ...opts, from: elif, more: { category: "harassment" } });
  const old = await report(aoife, "Sold me a ticket that wasn’t real.", { ...opts, from: dara });
  await post("/api/admin/warn", { user_id: finn.id, report_id: old }, aoife.token);
  await post(`/api/admin/reports/${old}/resolve`, { action: "warned" }, aoife.token);
  const looks = ["light", "dark"].flatMap((colorScheme) => [["wide", { width: 1280, height: 900 }], ["phone", { width: 390, height: 844 }]].map(([kind, size]) => [kind, size, colorScheme]));
  await Promise.all(looks.map(async ([kind, size, colorScheme]) => {
    const { page, load } = await browse(aoife, { name: "Aoife", size, colorScheme, locale: "en-GB", deviceScaleFactor: 2 });
    const shot = async (what) => { await sleep(900); await page.screenshot({ path: `${folder}/${kind}-${colorScheme}-${what}.png` }); };
    await load("#admin/reports");
    await at(page, "Reports");
    await shot("reports");
    await tab(page, "Closed").click();
    await shot("closed");
    await load("#admin/reports/" + id);
    await at(page, "Finn: spam");
    await shot("report");
    await button(page, "Send Finn a warning…").click();
    await page.locator(".adminask").scrollIntoViewIfNeeded();
    await shot("warning");
    await load("#admin/reports/log");
    await at(page, "What admins have done");
    await shot("log");
  }));
}

await run(cases, pictures);
