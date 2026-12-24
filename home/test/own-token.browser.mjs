// 🤖 own-token.browser.mjs: signing out of a space in one browser never locks
// the saved list, or another browser restored from it, out of that space, and
// the question it asks first is true. In
// real browsers, against a real home and a real space. Not part of `npm test`;
// run it when restoring, saving to the list or signing out change:
//
//   go build -o /tmp/eleven-home ./home && go build -o /tmp/lchat ./cmd/lchat
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/own-token.browser.mjs /tmp/eleven-home /tmp/lchat
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
// LCHAT_SHOTS=<folder> keeps pictures of the five questions and the menu; ONLY=<words> runs
// the cases with those words in their name.
// The rules themselves: test/owntoken.test.mjs, test/signout.test.mjs, internal/messenger/owntoken_test.go.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import * as C from "../../web/static/crypto.js";
import { SIGN_OUT_WORDS } from "../../web/static/signout.js";
import { TWO_KEYS_WORDS } from "../web/static/twokeys.js";

const [homeBin, spaceBin] = process.argv.slice(2);
if (!homeBin || !spaceBin) { console.error("usage: node home/test/own-token.browser.mjs <home binary> <lchat binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const freePort = () => new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const [homePort, spacePort] = [await freePort(), await freePort()];
const HOME = `http://localhost:${homePort}`, SPACE = `http://localhost:${spacePort}`, ADMIN = "own-token-test";
const dir = mkdtempSync(path.join(tmpdir(), "eleven-own-token-"));
const running = [
  spawn(homeBin, ["-addr", `127.0.0.1:${homePort}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" }),
  spawn(spaceBin, [], { stdio: "ignore", env: { ...process.env, ADDR: `127.0.0.1:${spacePort}`, LCHAT_DB: path.join(dir, "space.db"), LCHAT_ADMIN_TOKEN: ADMIN, LCHAT_HOME_ORIGIN: HOME } }),
];
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, read, ok = Boolean) {
  let last;
  for (let t = 0; t < 100; t++) {
    try { if (ok(last = await read())) return last; } catch (e) { last = e.message; } // the page may be on its way somewhere
    await sleep(100);
  }
  assert.fail(what + ": " + JSON.stringify(last));
}
const post = async (p, body, admin) => {
  const r = await fetch(SPACE + p, { method: "POST", headers: { "Content-Type": "application/json", ...(admin && { Authorization: "Bearer " + ADMIN }) }, body: JSON.stringify(body) });
  return { status: r.status, ...(await r.json().catch(() => ({}))) };
};
const me = async (token) => { const r = await fetch(SPACE + "/api/me?token=" + token); return { status: r.status, ...(await r.json().catch(() => ({}))) }; };

// member: somebody new in the space, with a chat to read and, unless `saved` is
// false, an account whose list holds the space.
async function member({ saved = true } = {}) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/admin/key-invites", { id: inv.id, wrapped: "", claim_hash: inv.claimHash }, true);
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  const kp = await C.generateUserKeypair(), gk = await C.generateKey();
  await post("/api/pubkey", { token, public_key: kp.publicKey });
  const { user_id } = await me(token);
  await post("/api/threads", { token, kind: "group", name_blob: await C.encrypt(gk.key, { name: "Rehearsal" }), members: [{ user_id, wrapped: await C.wrapThreadKey(gk.b64, kp.publicKey) }] });
  const session = { token, userPub: kp.publicKey, userPriv: kp.privateKey, name: "Sam" };
  const at = await (await browser.newContext()).newPage();
  const cdp = await at.context().newCDPSession(at);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal",
    hasResidentKey: true, hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true } });
  await at.goto(HOME);
  const account = await at.evaluate(async (servers) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const one = await core.runRegister(), dek = await c.generateDEK();
    await core.putBlob(one.token, await c.sealBlob({ v: 1, servers }, dek, { [one.credId]: await c.wrapDEK(dek, await c.kekFromPRF(one.prf)) }), "0");
    return { home_token: one.token, home_dek: await c.exportDEK(dek) };
  }, saved ? [{ url: SPACE, name: "Choir", credentials: session }] : []);
  const list = () => at.evaluate(async (a) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    return (await c.openBlob((await core.fetchBlob(a.home_token)).bytes, await c.importDEK(a.home_dek))).obj;
  }, account);
  const listed = async () => (await list()).servers[0]?.credentials;
  // relist: the person changes their list somewhere else.
  const relist = (servers, removed) => at.evaluate(async ([a, servers, removed]) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const dek = await c.importDEK(a.home_dek), got = await core.fetchBlob(a.home_token), { obj, keys } = await c.openBlob(got.bytes, dek);
    await core.putBlob(a.home_token, await c.sealBlob({ ...obj, servers, removed }, dek, keys), got.version);
  }, [account, servers, removed]);
  return { session, user_id, account, list, listed, relist };
}

// tab: a browser of theirs, signed in at home with the list open.
async function tab(who) {
  const ctx = await browser.newContext({ bypassCSP: true }), page = await ctx.newPage();
  page.setDefaultTimeout(15000);
  page.told = [];
  page.on("dialog", (d) => { page.told.push(d.message()); d.accept(); });
  await page.goto(HOME + "/api/features");
  await page.evaluate((a) => { for (const k in a) sessionStorage.setItem(k, a[k]); }, who.account);
  return page;
}
const session = (page) => page.evaluate(() => JSON.parse(localStorage.getItem("lchat_session") || "null"));
const reads = (page) => until("their chat is there", () => page.evaluate(() => document.body.innerText), (t) => t.includes("Rehearsal") && !t.includes("Reconnecting"));
// restored: a browser that opens the space from the list, and can read.
async function restored(who, { shared = false } = {}) {
  const page = await tab(who);
  if (shared) await page.context().route("**/api/device/token", (r) => r.abort());
  await page.goto(SPACE + "/?restore=1").catch(() => { /* it goes on to home */ });
  await until("restored", () => session(page), (s) => s && (s.token === who.session.token) === shared);
  await reads(page);
  return page;
}
// asked: what choosing "Sign out" says, by its name in signout.js.
const sheet = (page) => page.getByRole("dialog");
async function asked(page) {
  await page.evaluate(() => document.getElementById("menu-leave").click());
  const [title, body] = [await sheet(page).locator("h2").innerText(), await sheet(page).locator("p").innerText()];
  const which = Object.keys(SIGN_OUT_WORDS).find((k) => SIGN_OUT_WORDS[k].title === title && SIGN_OUT_WORDS[k].body === body);
  assert.deepEqual(await sheet(page).locator("button").allInnerTexts(),
    { saved: ["Sign out", "Cancel"], away: ["Sign out", "Cancel"], again: ["Sign out", "Save to your Eleven account", "Cancel"] }[which] || ["Save a way back in", "Sign out anyway", "Cancel"]);
  assert.equal(await page.evaluate(() => document.activeElement.textContent), ["saved", "away", "again"].includes(which) ? "Cancel" : "Save a way back in", "Enter never signs out");
  return which;
}
const cancel = async (page) => { await sheet(page).getByText("Cancel").click(); assert.equal(await sheet(page).count(), 0); assert(await session(page)); };
async function signOut(page, expected) {
  assert.equal(await asked(page), expected);
  await sheet(page).getByText(/^Sign out/).last().click();
  await until("signed out", async () => !(await session(page)));
  assert.deepEqual(await page.evaluate(() => ["lchat_list_token", "lchat_home_enrolled"].filter((k) => localStorage.getItem(k))), [], "nothing about who was here is left behind");
}
// addDevice: the same key on another of their devices, with a token of its own.
async function addDevice(who) {
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/device-invites", { token: who.session.token, id: inv.id, wrapped: "sealed", claim_hash: inv.claimHash });
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  assert(token && token !== who.session.token);
  return { ...who, session: { ...who.session, token } };
}
const saveNow = (page, session, opts = { auto: true }) => page.evaluate(async ([s, o]) =>
  (await import("/static/backup.js")).launchEnrol(s || JSON.parse(localStorage.getItem("lchat_session")), o), [session, opts]);
// here: a browser that joined on its own, with nothing saved.
async function here(who, also = {}) {
  const page = await tab(who);
  await page.goto(SPACE + "/api/version");
  await page.evaluate((all) => { for (const k in all) localStorage.setItem(k, all[k]); }, { lchat_session: JSON.stringify(who.session), ...also });
  await page.goto(SPACE);
  await reads(page);
  return page;
}
// menu: "Save to your Eleven account" in the space's menu, pressed as a person would.
async function menuSave(page) {
  await page.evaluate(() => { const b = document.getElementById("back-btn"); if (b && b.offsetParent) b.click(); });
  await page.locator("#menu-btn").click();
  await page.getByRole("menuitem", { name: "Save to your Eleven account" }).click();
}
const atHome = (page) => page.waitForURL(HOME + "/enroll**");
const saveThere = (page) => page.getByRole("button", { name: "Sign in and save" }).click();
const backInSpace = async (page) => { await until("back in the space", async () => page.url() === SPACE + "/" && !!(await session(page))); await reads(page); };
const stillIn = async (page) => { await page.reload(); await reads(page); };

// removed: an admin takes them out of the space, and the page hears of it.
async function removed(who, page) {
  assert.equal((await post(`/api/admin/users/${who.user_id}/remove`, { member: true }, true)).status, 200);
  await page.evaluate(async () => (await import("/static/shellstate.js")).ws.close());
  await until("told", () => page.evaluate(() => document.body.classList.contains("turned-away")));
}

const cases = {
  "two browsers restored from the list: signing out of one is signing out of one": async () => {
    const who = await member(), a = await restored(who), b = await restored(who);
    const [ta, tb] = [(await session(a)).token, (await session(b)).token];
    assert.notEqual(ta, tb);
    assert.equal((await me(ta)).device_count, 2);
    await signOut(a, "saved");
    assert.equal((await me(ta)).status, 403);
    await stillIn(b);
    assert.deepEqual(await who.listed(), who.session, "the list is as it was");
    await restored(who);
  },
  "the browser that first saved the space: signing out leaves the list working": async () => {
    const who = await member({ saved: false }), page = await tab(who);
    await page.goto(SPACE + "/api/version");
    await page.evaluate((s) => localStorage.setItem("lchat_session", JSON.stringify(s)), who.session);
    const save = () => page.evaluate(async () => (await import("/static/backup.js")).launchEnrol(JSON.parse(localStorage.getItem("lchat_session")), { auto: true }));
    await page.goto(SPACE);
    await reads(page);
    await save();
    await until("its own token", () => session(page), (s) => s && s.token !== who.session.token);
    await reads(page);
    assert.equal((await who.listed()).token, who.session.token);
    const own = (await session(page)).token;
    assert.equal((await me(own)).device_count, 1, "a token only the list has isn't a device");
    // Saving again hands over the same token: nothing to ask, nothing to swap.
    await save();
    await until("back from saving", async () => page.url() === SPACE + "/" && !!(await session(page)));
    await reads(page);
    assert.equal((await session(page)).token, own);
    assert.equal((await who.listed()).token, who.session.token);
    await signOut(page, "saved");
    assert.equal((await me(own)).status, 403);
    await restored(who);
  },
  "a browser that saved itself before this existed is moved off the list's token": async () => {
    const who = await member(), page = await tab(who);
    await page.goto(SPACE + "/api/version");
    await page.evaluate((s) => { localStorage.setItem("lchat_session", JSON.stringify(s)); localStorage.setItem("lchat_home_enrolled", "1"); }, who.session);
    const other = await page.context().newPage(); // a second tab of the same browser
    await Promise.all([page.goto(SPACE), other.goto(SPACE)]);
    await reads(page); await reads(other);
    const own = (await session(page)).token;
    assert.notEqual(own, who.session.token);
    assert.equal((await me(own)).device_count, 1, "two tabs are one device");
  },
  "a space that can't hand out a token: restoring still works, and so does the list after": async () => {
    const who = await member(), a = await restored(who, { shared: true }), b = await restored(who);
    await signOut(a, "saved");
    await stillIn(b);
    await restored(who);
  },
  "not saved: what's said depends on where else the key could be": async () => {
    const who = await member({ saved: false }), page = await here(who);
    assert.equal(await asked(page), "only");
    await cancel(page);
    // A save that's started at home and cancelled there isn't a save.
    await page.evaluate(async () => (await import("/static/backup.js")).launchEnrol(JSON.parse(localStorage.getItem("lchat_session"))));
    await page.waitForURL(HOME + "/enroll**");
    await page.goto(SPACE);
    await reads(page);
    assert.equal(await asked(page), "elsewhere", "the space has been told a list may have it");
    await cancel(page);
    // Something that would help can still be reached from the question.
    await asked(page);
    await sheet(page).getByText("Save a way back in").click();
    await sheet(page).getByText("Sign in with Eleven").waitFor();
  },
  "another device, or a space that doesn't answer: no promises": async () => {
    const who = await member({ saved: false }), page = await here(who);
    await page.route("**/api/me?*", (r) => r.abort());
    assert.equal(await asked(page), "elsewhere");
    await cancel(page);
    await page.unroute("**/api/me?*");
    assert.equal(await asked(page), "only");
    await cancel(page);
    const T = C.randomSecret(), inv = await C.deriveInvite(T);
    await post("/api/device-invites", { token: who.session.token, id: inv.id, wrapped: "sealed", claim_hash: inv.claimHash });
    await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
    await signOut(page, "elsewhere");
  },
  "another of their devices saves the same key: nothing to ask, and the list keeps the rest": async () => {
    const other = { url: "https://drama.example", name: "Drama", credentials: { token: "d", userPub: "dp", userPriv: "dk" } };
    for (const [flag, order] of [["starred", (choir) => [choir, other]], ["archived", (choir) => [other, choir]]]) {
      const who = await member(), older = await restored(who), second = await addDevice(who), page = await here(second);
      const choir = { url: SPACE, name: "Our choir", [flag]: true, credentials: who.session };
      await who.relist(order(choir));
      await saveNow(page);
      await until("back from saving, unasked", async () => page.url() === SPACE + "/" && !!(await session(page)));
      await reads(page);
      const saved = { ...choir, credentials: second.session };
      assert.deepEqual((await who.list()).servers, order(saved), "only the token is new");
      // The list's token is nobody's to sign out, the new one or the old.
      assert.notEqual((await session(page)).token, second.session.token);
      await signOut(page, "saved");
      assert.equal((await me(second.session.token)).status, 200);
      await restored(second);
      assert.equal((await me(who.session.token)).status, 200, "an app restored from the list before");
      await stillIn(older);
    }
  },
  "the same, from an installed app and from a space that's older than this": async () => {
    const who = await member(), second = await addDevice(who), app = await here(second);
    await app.addInitScript(() => Object.defineProperty(navigator, "standalone", { value: true }));
    await stillIn(app);
    const opened = app.waitForEvent("popup");
    await saveNow(app);
    await (await opened).getByText("You can close this tab").waitFor();
    assert.deepEqual(await who.listed(), second.session);
    await until("told it's saved", () => app.evaluate(() => !localStorage.getItem("lchat_home_enrol_pending")));
    await signOut(app, "saved"); // without a load since: the space still keeps the list's token
    await restored(second);

    // What a space sent before it had tokens to hand out, or keys of the second kind.
    const third = await addDevice(who), page = await tab(who);
    const { token, userPub, userPriv, name } = third.session;
    const old = { v: 1, entry: { url: SPACE, name: "Choir", credentials: { token, userPub, userPriv, name } }, nonce: "n", ret: SPACE };
    await page.goto(HOME + "/enroll#" + Buffer.from(JSON.stringify(old)).toString("base64url"));
    await page.getByRole("button", { name: "Sign in and save" }).click();
    await until("saved, unasked", async () => (await who.listed()).token, (t) => t === token);
    await restored(third);
  },
  "a key that isn't quite the same still asks, and neither answer loses one": async () => {
    const who = await member(), second = await addDevice(who), stranger = await member({ saved: false });
    const pq = (s, userPqPriv) => ({ ...s, userPqPriv });
    for (const [what, held, comes, replaced, words = TWO_KEYS_WORDS.same] of [
      ["only the list has a second kind of key", pq(who.session, "A"), second.session, pq(second.session, "A")],
      ["only this browser has", who.session, pq(second.session, "B"), pq(second.session, "B")],
      ["each has another", pq(who.session, "A"), pq(second.session, "B"), pq(second.session, "B")],
      ["another membership", stranger.session, second.session, second.session, TWO_KEYS_WORDS.two],
    ]) for (const [choice, after] of [[words.keep, held], [words.replace, replaced]]) {
      const page = await here(second);
      await who.relist([{ url: SPACE, name: "Choir", credentials: held }]);
      await saveNow(page, comes);
      await page.getByRole("button", { name: words.replace }).waitFor();
      assert.deepEqual(await who.listed(), held, "nothing yet: " + what);
      await page.getByRole("button", { name: choice }).click();
      await until(what + ", " + choice, () => who.listed(), (l) => { assert.deepEqual(l, after); return true; });
      await page.context().close();
    }
  },
  "removed and invited back: the space says the saved key has stopped, and saving the new one leads": async () => {
    const who = await member(), again = await member({ saved: false });
    const page = await here({ ...who, session: again.session });
    assert.equal((await post(`/api/admin/users/${who.user_id}/remove`, { member: true }, true)).status, 200);
    await saveNow(page);
    const lead = page.locator("#actions button").first();
    await until("asked", () => lead.innerText(), (t) => t === TWO_KEYS_WORDS.dead.replace);
    assert.deepEqual(await who.listed(), who.session);
    await lead.click();
    await until("back from saving", async () => page.url() === SPACE + "/" && !!(await session(page)));
    assert.deepEqual(await who.listed(), again.session);
    await restored({ ...who, session: again.session });
  },
  "an old record of a save isn't taken as one, and doesn't pass to the next person": async () => {
    const who = await member({ saved: false }), page = await here(who, { lchat_home_enrolled: "1" });
    await signOut(page, "elsewhere");
    const next = await member({ saved: false });
    await page.goto(SPACE + "/api/version");
    await page.evaluate((s) => localStorage.setItem("lchat_session", JSON.stringify(s)), next.session);
    await page.goto(SPACE);
    await reads(page);
    await signOut(page, "only");
  },
  "saved a while ago: the question says when to save again, and a cancelled trip doesn't count": async () => {
    const who = await member(), page = await restored(who);
    await stillIn(page);
    assert.equal(await asked(page), "again");
    await sheet(page).getByRole("button", { name: "Save to your Eleven account" }).click();
    await atHome(page);
    await page.getByRole("button", { name: "Cancel" }).click();
    await backInSpace(page);
    assert.equal(await asked(page), "elsewhere", "nothing says it's saved now");
    await cancel(page);
    assert.equal(await page.locator("#backup-banner").isVisible(), false, "and nobody is nagged for changing their mind");
    // A finished one does.
    await menuSave(page);
    await atHome(page);
    await saveThere(page);
    await backInSpace(page);
    assert.equal(await asked(page), "saved");
    await cancel(page);
    assert.deepEqual(await who.listed(), who.session, "the same token as before");
    await stillIn(page);
    assert.equal(await asked(page), "again", "it was true then");
    await cancel(page);
  },
  "a space that's gone from the list is put back": async () => {
    const who = await member(), page = await restored(who);
    await stillIn(page);
    await who.relist([], [{ url: SPACE, ts: Date.now() }]);
    assert.equal(await who.listed(), undefined);
    assert.equal(await asked(page), "again");
    await sheet(page).getByRole("button", { name: "Save to your Eleven account" }).click();
    await atHome(page);
    await saveThere(page);
    await backInSpace(page);
    assert.deepEqual(await who.listed(), who.session);
    assert.equal((await who.list()).removed, undefined, "or the apps would take it off again");
    await signOut(page, "saved");
    await restored(who);
  },
  "a list with another membership: they choose, and only the one they save is called saved": async () => {
    const who = await member(), page = await restored(who), other = await member({ saved: false });
    await stillIn(page);
    await who.relist([{ url: SPACE, name: "Choir", credentials: other.session }]);
    for (const [choice, held, says] of [["Keep what I have", other.session, "elsewhere"], ["Replace my saved access", who.session, "saved"]]) {
      await menuSave(page);
      await atHome(page);
      await saveThere(page);
      await page.getByRole("button", { name: choice }).click();
      if (says === "elsewhere") { await page.getByText("nothing changed").waitFor(); await page.goto(SPACE); }
      await backInSpace(page);
      assert.deepEqual(await who.listed(), held);
      assert.equal(await asked(page), says);
      await cancel(page);
    }
  },
  "an installed app hears that its save finished": async () => {
    const who = await member(), page = await restored(who);
    await page.addInitScript(() => Object.defineProperty(navigator, "standalone", { value: true }));
    await stillIn(page);
    assert.equal(await asked(page), "again");
    const opened = page.waitForEvent("popup");
    await sheet(page).getByRole("button", { name: "Save to your Eleven account" }).click();
    const there = await opened;
    assert.equal(await asked(page), "elsewhere", "not until home says so");
    await cancel(page);
    await there.getByRole("button", { name: "Sign in and save" }).click();
    await there.getByText("You can close this tab").waitFor();
    await until("confirmed", () => page.evaluate(() => !localStorage.getItem("lchat_home_enrol_pending")));
    assert.equal(await asked(page), "saved");
    await cancel(page);
  },
  "signed out by the space: the key it held can't be put on the list": async () => {
    // Their list has something better by now: they've joined again somewhere else.
    const who = await member(), page = await restored(who), again = await member({ saved: false });
    await stillIn(page);
    await who.relist([{ url: SPACE, name: "Choir", credentials: again.session }]);
    await page.locator("#menu-btn").click();
    assert.equal(await page.locator("#menu-save").isVisible(), true);
    await page.locator("#menu-btn").click();
    await removed(who, page);
    await page.locator("#menu-btn").click();
    assert.equal(await page.locator("#menu-add-device").isVisible(), true);
    assert.equal(await page.locator("#menu-save").isVisible(), false);
    await page.locator("#menu-btn").click();
    assert.equal(await asked(page), "away");
    await cancel(page);
    // Any other way there: the same.
    await page.evaluate(async () => (await import("/static/backup.js")).launchEnrol(JSON.parse(localStorage.getItem("lchat_session"))));
    await sleep(500);
    assert.equal(page.url(), SPACE + "/");
    assert.equal(await page.evaluate(() => localStorage.getItem("lchat_home_enrol_pending")), null);
    await signOut(page, "away");
    assert.deepEqual(await who.listed(), again.session);
    await restored({ ...who, session: again.session });
    // Somebody who never saved, too.
    const other = await member({ saved: false }), alone = await here(other);
    await removed(other, alone);
    await signOut(alone, "away");
  },
  "each button of the sign-out question fits on a line": async () => {
    const page = await restored(await member());
    await stillIn(page);
    for (const width of [1280, 390, 320]) {
      await page.setViewportSize({ width, height: 800 });
      assert.equal(await asked(page), "again");
      const lines = await sheet(page).locator("button").evaluateAll((all) => all.map((b) => {
        const r = document.createRange();
        r.selectNodeContents(b);
        return [b.textContent, new Set([...r.getClientRects()].map((x) => Math.round(x.top))).size, r.getBoundingClientRect().width <= b.clientWidth];
      }));
      for (const [text, n, fits] of lines) assert(n === 1 && fits, `${text}, at ${width} px`);
      await cancel(page);
    }
  },
  "the menu fits each of its items on a line, and has only the ones that apply": async () => {
    const page = await restored(await member());
    for (const width of [1280, 721, 390, 320]) {
      await page.setViewportSize({ width, height: 800 });
      await page.evaluate(() => { const b = document.getElementById("back-btn"); if (b && b.offsetParent) b.click(); });
      await page.locator("#menu-btn").click();
      const at = await page.evaluate(() => {
        const box = document.getElementById("menu").getBoundingClientRect(), r = document.createRange();
        r.selectNodeContents(document.getElementById("menu-save"));
        return { left: box.left, right: box.right, lines: new Set([...r.getClientRects()].map((x) => Math.round(x.top))).size };
      });
      assert(at.left >= 0 && at.right <= width, `${width}: ${JSON.stringify(at)}`);
      assert.equal(at.lines, 1, width + " px");
      assert.equal(await page.locator("#menu-upgrade").isVisible(), false, "nothing to upgrade here");
      await page.locator("#menu-btn").click();
    }
  },
  "removing the member still ends everything": async () => {
    const who = await member(), a = await restored(who), own = (await session(a)).token;
    assert.equal((await post(`/api/admin/users/${who.user_id}/remove`, { member: true }, true)).status, 200);
    for (const t of [own, who.session.token]) assert.equal((await me(t)).status, 403);
    assert.equal((await post("/api/device/token", { token: who.session.token })).status, 403);
  },
};

if (process.env.LCHAT_SHOTS) cases["pictures of the five questions"] = async () => {
  const saved = await member(), alone = await member({ saved: false }), two = await member({ saved: false });
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/device-invites", { token: two.session.token, id: inv.id, wrapped: "sealed", claim_hash: inv.claimHash });
  const before = await restored(await member());
  await stillIn(before);
  const out = await member(), gone = await restored(out);
  await removed(out, gone);
  const pages = { away: gone, again: before, saved: await restored(saved), only: await here(alone), elsewhere: await here(two) };
  for (const [name, page] of Object.entries(pages)) for (const [size, width, height] of [["narrow", 320, 700], ["phone", 390, 844], ["desktop", 1280, 800]]) {
    await page.setViewportSize({ width, height });
    for (const colorScheme of ["light", "dark"]) {
      await page.emulateMedia({ colorScheme });
      if (name === "saved") {
        if (size !== "desktop") await page.evaluate(() => document.getElementById("back-btn").click());
        await page.locator("#menu-btn").click();
        await page.screenshot({ path: path.join(process.env.LCHAT_SHOTS, `web-menu-${size}-${colorScheme}.png`) });
        await page.locator("#menu-btn").click();
      }
      assert.equal(await asked(page), name);
      await page.screenshot({ path: path.join(process.env.LCHAT_SHOTS, `web-${name}-${size}-${colorScheme}.png`) });
      await cancel(page);
    }
  }
};

let failed = 0;
try {
  for (let t = 0; t < 50; t++) { try { await fetch(HOME); await fetch(SPACE + "/api/version"); break; } catch { await sleep(100); } }
  for (const [name, run] of Object.entries(cases)) {
    if (process.env.ONLY && !name.includes(process.env.ONLY)) continue;
    try { await run(); console.log("ok   " + name); }
    catch (err) { failed++; console.log("FAIL " + name + "\n" + err.stack); }
    for (const c of browser.contexts()) await c.close();
  }
} finally {
  await browser.close();
  running.forEach((p) => p.kill());
  rmSync(dir, { recursive: true, force: true });
}
process.exit(failed ? 1 : 0);
