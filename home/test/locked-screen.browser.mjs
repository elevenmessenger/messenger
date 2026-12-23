// 🤖 locked-screen.browser.mjs: the locked list in a real browser, from the
// button to an open list, for each kind of account. Not part of `npm test`; run
// it when the locked screen changes:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/locked-screen.browser.mjs /tmp/eleven-home [folder for screenshots]
//
// It starts that home server on a spare port with a throwaway database. Each
// case makes its own account and a locked list with the keys the case needs, and
// plays the other device from here over the real relay (approvals.js).
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { formatSAS, newApprovalKeys, sasFor, wrapForNewDevice } from "../web/static/approvals.js";
import { importDEK } from "../web/static/crypto.js";

const [bin, shots] = process.argv.slice(2);
if (!bin) { console.error("usage: node home/test/locked-screen.browser.mjs <home binary> [screenshots folder]"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const HOME = `http://localhost:${port}`;
const dir = mkdtempSync(path.join(tmpdir(), "eleven-locked-"));
const server = spawn(bin, ["-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" });
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const PHRASE = "correct-horse-battery-staple-orbit-velvet-lantern";

// lockedList: an account signed in here whose list this browser can't open.
// `has`: which of passkey, phrase and device hold a key to it.
async function lockedList(has) {
  const ctx = await browser.newContext({ viewport: { width: 700, height: 760 } });
  const page = await ctx.newPage();
  page.setDefaultTimeout(12000);
  page.errors = [];
  page.on("pageerror", (e) => page.errors.push(e.message));
  const cdp = await ctx.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: {
    protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true,
    hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true,
  } });
  // The phrase's own sign-in needs its whole make card; this only needs home to
  // say there is one, since the unlock itself is the key in the list.
  if (has.includes("phrase")) {
    await ctx.route("**/api/anchors", async (route) => {
      const r = await route.fetch();
      const body = await r.json();
      body.anchors = [...(body.anchors || []), { kind: "phrase", id: "phrase" }];
      await route.fulfill({ response: r, json: body });
    });
  }
  await page.goto(HOME);
  const made = await page.evaluate(async ([has, words]) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js"), p = await import("/static/phrase.js");
    const one = await core.runRegister();
    const two = await core.runLogin(); // the other device's own session
    const dek = await c.generateDEK();
    const keys = {};
    if (has.includes("passkey")) keys[one.credId] = await c.wrapDEK(dek, await c.kekFromPRF(one.prf));
    if (has.includes("device")) keys["device/" + "A".repeat(22)] = "x";
    if (has.includes("phrase")) keys["phrase/v1"] = await p.wrapDEKForPhrase(dek, (await p.derivePhrase(words)).kek);
    await core.putBlob(one.token, await c.sealBlob({ v: 1, servers: [{ url: "https://a.test", name: "The Commons" }] }, dek, keys), "0");
    localStorage.setItem("home_session", JSON.stringify({ token: one.token, method: "email" })); // stay signed in
    localStorage.setItem("home_session_expires", String(Date.now() + 3600e3));
    return { token: two.token, dek: await c.exportDEK(dek) };
  }, [has, PHRASE]);
  await page.reload();
  await page.waitForSelector("#vault-sealed:not(.hidden)");
  return { ctx, page, ...made };
}

const see = (page) => page.evaluate(() => {
  const at = (id) => { const e = document.getElementById(id); return e && e.offsetParent ? e.textContent.trim() : ""; };
  return { title: at("vault-title"), line: at("locked-line"), code: at("locked-code"), button: at("locked-go"), link: at("locked-link") };
});
const until = (page, id, text) => page.waitForFunction(([id, text]) => {
  const e = document.getElementById(id);
  return e.offsetParent && e.textContent.includes(text);
}, [id, text]);
const focused = (page) => page.evaluate(() => document.activeElement.id);
const rows = (page) => page.$$eval("#no-device .way-t", (all) => all.filter((e) => e.offsetParent).map((e) => e.textContent));
const open = async (page) => {
  await until(page, "vault-title", "Your Eleven spaces");
  assert.match(await page.textContent("#spaces"), /The Commons/);
};

// shot: light, dark, and a narrow page (what 400% zoom gives a laptop).
async function shot(page, name) {
  if (!shots) return;
  await page.waitForTimeout(450);
  for (const colorScheme of ["light", "dark"]) {
    await page.emulateMedia({ colorScheme });
    await page.locator("main.card").screenshot({ path: path.join(shots, `web-${name}-${colorScheme}.png`) });
  }
  await page.emulateMedia({ colorScheme: "light" });
  await page.setViewportSize({ width: 320, height: 760 });
  const wide = await page.evaluate(() => [...document.querySelectorAll("main.card *")]
    .filter((e) => e.offsetParent && e.getBoundingClientRect().right > 320).map((e) => e.id || e.className || e.tagName));
  assert.deepEqual(wide, [], name + " fits 320 px");
  await page.screenshot({ path: path.join(shots, `web-${name}-narrow.png`) });
  await page.setViewportSize({ width: 700, height: 760 });
}

// otherDevice: a device that has the list open, answering over the relay.
function otherDevice(a) {
  const call = async (p, method = "GET", body) => {
    const r = await fetch(HOME + "/api/approvals" + p, { method,
      headers: { Authorization: "Bearer " + a.token, "Content-Type": "application/json" }, body: body && JSON.stringify(body) });
    return { status: r.status, body: r.ok ? await r.json().catch(() => ({})) : {} };
  };
  let keys, req;
  const wait = async (get) => { for (let i = 0; i < 100; i++) { const v = await get(); if (v) return v; await sleep(80); } throw new Error("the page never asked"); };
  return {
    async answer() {
      req = await wait(async () => (await call("")).body.approvals?.[0]);
      keys = await newApprovalKeys();
      const r = await call("/" + req.id + "/contribute", "POST", { pub: keys.pub, nonce: keys.nonce });
      assert.ok(r.status < 300, "contribute: HTTP " + r.status);
    },
    async code() {
      this.v = await wait(async () => { const v = (await call("/" + req.id)).body; return v.pub_n ? v : null; });
      return formatSAS(await sasFor(this.v.pub_n, this.v.nonce_n, keys.pub, keys.nonce));
    },
    async allow() {
      const wrap = await wrapForNewDevice(await importDEK(a.dek), this.v.pub_n, keys);
      const r = await call("/" + req.id + "/approve", "POST", { wrap });
      assert.ok(r.status < 300, "approve: HTTP " + r.status);
    },
    decline: () => call("/" + req.id, "DELETE"),
    gone: async () => (await call("/" + req.id)).status === 404,
  };
}

const cases = {
  "a saved key leads, and opens the list": async () => {
    const a = await lockedList(["passkey", "phrase", "device"]);
    await until(a.page, "locked-go", "Unlock with your passkey");
    assert.equal((await see(a.page)).link, "Other ways to unlock");
    await shot(a.page, "key");
    await a.page.click("#locked-link");
    await until(a.page, "out-device", "Unlock from another device");
    assert.deepEqual(await rows(a.page), ["Use your sign-in phrase", "Unlock from another device", "Ask someone to re-invite you", "Use a different account"]);
    await shot(a.page, "sheet-key");
    await a.page.click("#out-back");
    assert.equal(await focused(a.page), "locked-link");
    await a.page.click("#locked-go");
    await open(a.page);
    return a;
  },
  "another device leads; the phrase is one tap behind the link": async () => {
    const a = await lockedList(["phrase", "device"]);
    await until(a.page, "locked-go", "Unlock from another device");
    assert.deepEqual(await see(a.page), { title: "Unlock your spaces", code: "",
      line: "Your spaces are locked in this browser. Unlock them once and it’ll remember.",
      button: "Unlock from another device", link: "Use your phrase or another way" });
    await shot(a.page, "both");
    await a.page.click("#locked-link");
    await until(a.page, "out-title", "Other ways in");
    assert.equal(await focused(a.page), "out-title");
    assert.deepEqual(await rows(a.page), ["Use your sign-in phrase", "Ask someone to re-invite you", "Start fresh", "Use a different account"]);
    await a.page.waitForSelector("#out-support:not(.hidden)");
    await shot(a.page, "sheet-both");
    await a.page.click("#out-phrase");
    await a.page.waitForSelector("#sealed-phrase-slot:not(.hidden) input, #sealed-phrase-slot:not(.hidden) textarea");
    assert.equal((await see(a.page)).button, "", "the phrase has the card to itself");
    await shot(a.page, "phrase");
    await a.page.click("#sealed-phrase-cancel");
    assert.equal(await focused(a.page), "locked-go");
    await a.page.click("#locked-link");
    await a.page.click("#out-phrase");
    await a.page.keyboard.type(PHRASE);
    await a.page.keyboard.press("Enter");
    await open(a.page);
    return a;
  },
  "asking a device: wait, compare, allow": async () => {
    const a = await lockedList(["phrase", "device"]);
    await until(a.page, "locked-go", "Unlock from another device");
    await a.page.click("#locked-go");
    await until(a.page, "vault-title", "Open Eleven on your other device");
    assert.equal(await focused(a.page), "vault-title");
    assert.equal((await see(a.page)).button, "", "nothing to press while it waits");
    await shot(a.page, "waiting");
    await a.page.click("#locked-link"); // looking elsewhere: the code comes and gets them
    const d = otherDevice(a);
    await d.answer();
    await until(a.page, "vault-title", "Same code on both?");
    assert.equal(await focused(a.page), "locked-code", "the code, not They match");
    const s = await see(a.page);
    assert.deepEqual([s.code, s.button, s.link], [await d.code(), "They match", "They don’t match"]);
    await shot(a.page, "codes");
    await a.page.keyboard.press("Enter"); // on the code: nothing
    assert.equal((await see(a.page)).title, "Same code on both?");
    await a.page.click("#locked-go");
    await until(a.page, "vault-title", "Now tap Allow on your other device");
    assert.equal(await focused(a.page), "vault-title");
    await shot(a.page, "allow");
    await d.allow();
    await open(a.page);
    return a;
  },
  "they don't match: stopped, and the request is gone": async () => {
    const a = await lockedList(["device"]);
    await until(a.page, "locked-link", "I don’t have another device");
    await shot(a.page, "device");
    await a.page.click("#locked-go");
    const d = otherDevice(a);
    await d.answer();
    await until(a.page, "locked-link", "They don’t match");
    await a.page.click("#locked-link");
    await until(a.page, "locked-line", "Stopped. Nothing was shared.");
    assert.equal((await see(a.page)).button, "Ask again");
    await sleep(200);
    assert.ok(await d.gone());
    await shot(a.page, "stopped");
    return a;
  },
  "the other device says no; picking another way takes a request back": async () => {
    const a = await lockedList(["phrase", "device"]);
    await until(a.page, "locked-go", "Unlock from another device");
    await a.page.click("#locked-go");
    let d = otherDevice(a);
    await d.answer();
    await d.decline();
    await until(a.page, "locked-line", "Your other device said no.");
    assert.equal((await see(a.page)).link, "Use your phrase or another way");
    await shot(a.page, "said-no");
    await a.page.click("#locked-go");
    await until(a.page, "vault-title", "Open Eleven on your other device");
    d = otherDevice(a);
    await d.answer();
    await until(a.page, "locked-link", "They don’t match");
    await a.page.click("#locked-link");
    await until(a.page, "locked-go", "Ask again");
    await a.page.click("#locked-go");
    await until(a.page, "vault-title", "Open Eleven on your other device");
    await a.page.click("#locked-link");
    await a.page.click("#out-phrase");
    await a.page.waitForSelector("#sealed-phrase-slot:not(.hidden)");
    await a.page.click("#sealed-phrase-cancel");
    assert.equal((await see(a.page)).title, "Unlock your spaces", "as it was, not Ask again");
    return a;
  },
  "a phrase is the only way: it leads, and losing it can start fresh": async () => {
    const a = await lockedList(["phrase"]);
    await until(a.page, "locked-go", "Use your sign-in phrase");
    assert.equal((await see(a.page)).link, "I’ve lost my phrase");
    await shot(a.page, "phrase-only");
    await a.page.click("#locked-link");
    await until(a.page, "out-note", "Your spaces are locked with your phrase.");
    assert.deepEqual(await rows(a.page), ["Ask someone to re-invite you", "Start fresh", "Use a different account"]);
    await shot(a.page, "sheet-phrase-only");
    await a.page.click("#out-fresh");
    await until(a.page, "fresh-lost", "Your old phrase will stop working.");
    return a;
  },
  "offline: only Try again, and it recovers": async () => {
    const a = await lockedList(["phrase", "device"]);
    await until(a.page, "locked-go", "Unlock from another device");
    await a.ctx.route("**/api/blob", (r) => r.abort());
    await a.page.click("#locked-link");
    await a.page.click("#out-back"); // the card looks again
    await until(a.page, "locked-go", "Try again");
    const s = await see(a.page);
    assert.deepEqual([s.line, s.link], ["Eleven couldn’t check your spaces just now. You may be offline.", ""]);
    await shot(a.page, "offline");
    await a.ctx.unroute("**/api/blob");
    await a.page.click("#locked-go");
    await until(a.page, "locked-go", "Unlock from another device");
    assert.equal(await focused(a.page), "locked-go");
    return a;
  },
  "a different account signs out": async () => {
    const a = await lockedList(["device"]);
    await until(a.page, "locked-go", "Unlock from another device");
    await a.page.click("#locked-link");
    await a.page.click("#out-account");
    await a.page.waitForSelector("#signed-out:not(.hidden)");
    assert.equal(await a.page.isVisible("#no-device"), false);
    return a;
  },
};

let failures = 0;
try {
  for (let i = 0; ; i++) {
    if (await fetch(HOME + "/healthz").then((r) => r.ok, () => false)) break;
    if (i > 100) throw new Error("the home server didn't start");
    await sleep(100);
  }
  const queue = Object.entries(cases);
  await Promise.all([1, 2, 3].map(async () => {
    for (let next; (next = queue.shift());) {
      const [name, run] = next;
      try {
        const t = await run();
        assert.deepEqual(t.page.errors, [], "no page errors");
        await t.ctx.close();
        console.log("PASS  " + name);
      } catch (e) { failures++; console.log("FAIL  " + name + "  —  " + e.message.split("\n").slice(0, 6).join(" ")); }
    }
  }));
} finally {
  await browser.close();
  server.kill();
  rmSync(dir, { recursive: true, force: true });
}
console.log(failures ? `\n${failures} FAILED` : "\nALL PASSED");
process.exit(failures ? 1 : 0);
