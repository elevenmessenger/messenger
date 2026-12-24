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
// LCHAT_SHOTS=<folder> keeps pictures of the three questions; ONLY=<words> runs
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
  const listed = () => at.evaluate(async (a) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const s = (await c.openBlob((await core.fetchBlob(a.home_token)).bytes, await c.importDEK(a.home_dek))).obj.servers[0];
    return s && s.credentials;
  }, account);
  return { session, user_id, account, listed };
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
// asked: what choosing "Sign out" says, as "saved", "elsewhere" or "only".
const sheet = (page) => page.getByRole("dialog");
async function asked(page) {
  await page.evaluate(() => document.getElementById("menu-leave").click());
  const [title, body] = [await sheet(page).locator("h2").innerText(), await sheet(page).locator("p").innerText()];
  const which = Object.keys(SIGN_OUT_WORDS).find((k) => SIGN_OUT_WORDS[k].title === title && SIGN_OUT_WORDS[k].body === body);
  assert.deepEqual(await sheet(page).locator("button").allInnerTexts(),
    which === "saved" ? ["Sign out", "Cancel"] : ["Save a way back in", "Sign out anyway", "Cancel"]);
  assert.equal(await page.evaluate(() => document.activeElement.textContent), which === "saved" ? "Cancel" : "Save a way back in", "Enter never signs out");
  return which;
}
const cancel = async (page) => { await sheet(page).getByText("Cancel").click(); assert.equal(await sheet(page).count(), 0); assert(await session(page)); };
async function signOut(page, expected) {
  assert.equal(await asked(page), expected);
  await sheet(page).getByText(/^Sign out/).last().click();
  await until("signed out", async () => !(await session(page)));
  assert.deepEqual(await page.evaluate(() => ["lchat_list_token", "lchat_home_enrolled"].filter((k) => localStorage.getItem(k))), [], "nothing about who was here is left behind");
}
// here: a browser that joined on its own, with nothing saved.
async function here(who, also = {}) {
  const page = await tab(who);
  await page.goto(SPACE + "/api/version");
  await page.evaluate((all) => { for (const k in all) localStorage.setItem(k, all[k]); }, { lchat_session: JSON.stringify(who.session), ...also });
  await page.goto(SPACE);
  await reads(page);
  return page;
}
const stillIn = async (page) => { await page.reload(); await reads(page); };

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
  "removing the member still ends everything": async () => {
    const who = await member(), a = await restored(who), own = (await session(a)).token;
    assert.equal((await post(`/api/admin/users/${who.user_id}/remove`, { member: true }, true)).status, 200);
    for (const t of [own, who.session.token]) assert.equal((await me(t)).status, 403);
    assert.equal((await post("/api/device/token", { token: who.session.token })).status, 403);
  },
};

if (process.env.LCHAT_SHOTS) cases["pictures of the three questions"] = async () => {
  const saved = await member(), alone = await member({ saved: false }), two = await member({ saved: false });
  const T = C.randomSecret(), inv = await C.deriveInvite(T);
  await post("/api/device-invites", { token: two.session.token, id: inv.id, wrapped: "sealed", claim_hash: inv.claimHash });
  const pages = { saved: await restored(saved), only: await here(alone), elsewhere: await here(two) };
  for (const [name, page] of Object.entries(pages)) for (const [size, width, height] of [["phone", 390, 844], ["desktop", 1280, 800]]) {
    await page.setViewportSize({ width, height });
    for (const colorScheme of ["light", "dark"]) {
      await page.emulateMedia({ colorScheme });
      if (name === "saved") {
        if (size === "phone") await page.evaluate(() => document.getElementById("back-btn").click());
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
