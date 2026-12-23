// 🤖 passkeyrig.mjs: a real browser with a pretend password manager, against a
// real home server on a spare port with a throwaway database. The tests that use
// passkeys share it: passkey-entry, key-fix and fresh-key (.browser.mjs).
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";

const [bin, shots] = process.argv.slice(2);
if (!bin) { console.error(`usage: node ${path.relative(".", process.argv[1])} <home binary> [folder for screenshots]`); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
export const HOME = `http://localhost:${port}`;
const dir = mkdtempSync(path.join(tmpdir(), "eleven-keys-"));
const server = spawn(bin, ["-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" });
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const PHRASE = "correct-horse-battery-staple-orbit-velvet-lantern";
export const AUTHENTICATOR = { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true,
  hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true };

// account: signed out here, with a passkey that has no key to the saved list.
// The list opens with a phrase, on another device unless `elsewhere` is off, and,
// with `device`, with this browser's own key. `mismatch`: the passkey has a key,
// made where it derives differently, so it opens nothing here. `works`: it has
// one that opens the list. `phrase`: off for an account that never made one.
export async function account({ device = false, elsewhere = true, mismatch = false, works = false, phrase = true } = {}) {
  const ctx = await browser.newContext();
  const page = await ctx.newPage();
  page.setDefaultTimeout(12000);
  page.errors = [];
  page.on("pageerror", (e) => page.errors.push(e.message));
  page.sent = [];
  page.on("request", (r) => page.sent.push(r.url() + "\n" + (r.postDataBuffer() || Buffer.alloc(0)).toString("latin1")));
  const cdp = await ctx.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", { options: AUTHENTICATOR });
  // As in locked-screen.browser.mjs: home only has to say there is a phrase.
  await ctx.route("**/api/anchors", async (route) => {
    const r = await route.fetch();
    const body = await r.json();
    if (phrase) body.anchors = [...(body.anchors || []), { kind: "phrase", id: "phrase" }];
    await route.fulfill({ response: r, json: body });
  });
  await page.goto(HOME);
  const made = await page.evaluate(async ([device, elsewhere, mismatch, works, phrase, words]) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const p = await import("/static/phrase.js"), d = await import("/static/devicekey.js");
    const one = await core.runRegister();
    const dek = await c.generateDEK();
    let list = { obj: { v: 1, servers: [{ url: "https://a.test", name: "The Commons" }] },
      keys: phrase ? { "phrase/v1": await p.wrapDEKForPhrase(dek, (await p.derivePhrase(words)).kek) } : {} };
    if (elsewhere) list.keys["device/BBBBBBBBBBBBBBBBBBBBBB"] = "someone else's";
    if (mismatch) list.keys[one.credId] = await c.wrapDEK(dek, await c.kekFromPRF(new Uint8Array(32).fill(9)));
    if (works) list.keys[one.credId] = await c.wrapDEK(dek, await c.kekFromPRF(one.prf));
    if (device) {
      const mine = await d.ensureDevice();
      await d.trustDEK(mine, dek);
      list = d.withDeviceWrap(list, { id: mine.id, label: mine.label, pub: mine.pub, added: 1 }, await d.wrapDEKForDevice(dek, mine.pub));
    }
    await core.putBlob(one.token, await c.sealBlob(list.obj, dek, list.keys), "0");
    localStorage.setItem("home_last_signin", "passkey");
    return { token: one.token, credId: one.credId, dek: await c.exportDEK(dek), keys: list.keys, prf: [...new Uint8Array(one.prf)] };
  }, [device, elsewhere, mismatch, works, phrase, PHRASE]);
  await page.reload();
  return { ctx, page, cdp, authenticatorId, ...made };
}

// ---- what the person does ------------------------------------------------------

export const signIn = (a) => a.page.click("#signin");
export const locked = (a) => a.page.waitForSelector("#vault-sealed:not(.hidden) #locked-go");
export const opened = async (a) => {
  await a.page.waitForFunction(() => { const e = document.getElementById("spaces"); return e.offsetParent && e.textContent.includes("The Commons"); });
};
export async function usePhrase(a) {
  await a.page.click("#locked-link");
  await a.page.click("#out-phrase");
  await a.page.waitForSelector("#sealed-phrase-slot:not(.hidden) input, #sealed-phrase-slot:not(.hidden) textarea");
  await a.page.keyboard.type(PHRASE);
  await a.page.keyboard.press("Enter");
  await opened(a);
}
export async function signInOptions(a) {
  await a.page.click("#account-menu-btn");
  await a.page.click("#how-signin");
  await a.page.waitForSelector('#methods li[data-key^="passkey/"]');
}
export async function startAdd(a) {
  await a.page.click('#methods li[data-key^="passkey/"] .icon-kebab');
  await a.page.click('[aria-label="Add another Passkey"]:visible');
}
// anotherManager: the browser won't save two passkeys for one account in one
// password manager, so the next one goes in a new one.
export async function anotherManager(a) {
  await a.cdp.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId: a.authenticatorId });
  ({ authenticatorId: a.authenticatorId } = await a.cdp.send("WebAuthn.addVirtualAuthenticator", { options: AUTHENTICATOR }));
}

// lockedOn: the locked screen, settled on this button and this link.
export async function lockedOn(a, button, link) {
  await locked(a);
  const see = () => a.page.evaluate(() => ["locked-go", "locked-link"].map((id) => {
    const e = document.getElementById(id);
    return e.offsetParent ? e.textContent.trim() : "";
  }));
  for (let t = 0; t < 40 && (await see()).join() !== [button, link].join(); t++) await sleep(100);
  assert.deepEqual(await see(), [button, link]);
  assert.equal(await a.page.isVisible("#newhere"), false, "nobody who just signed in is asked if they're new");
  assert.equal((await a.page.textContent("#status")).trim(), "", "no error");
}
export const rows = (a) => a.page.$$eval("#no-device button[id]", (all) => all.filter((e) => e.offsetParent).map((e) => e.id));
// untouched: the saved list has the keys it had, and maybe this browser's own.
export async function untouched(a) {
  await sleep(700); // anything quiet has had its chance
  const keys = await stored(a);
  for (const [name, wrap] of Object.entries(a.keys)) assert.equal(keys[name], wrap, "as it was: " + name);
}

// ---- what must be true afterwards ------------------------------------------------

export const stored = (a) => a.page.evaluate(async (token) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  return c.unpackBlob((await core.fetchBlob(token)).bytes).keys;
}, a.token);
export async function entryFor(a, credId, ms = 4000) {
  for (let t = 0; ; t += 100) {
    const keys = await stored(a);
    if (keys[credId]) return keys;
    if (t >= ms) return null;
    await sleep(100);
  }
}
// opensAlone: the passkey in the browser's manager opens the list by itself.
export async function opensAlone(a, credId = a.credId) {
  const keys = await entryFor(a, credId);
  assert.ok(keys, "the passkey has a key to the saved list");
  for (const [name, wrap] of Object.entries(a.keys)) assert.equal(keys[name], wrap, "kept: " + name);
  const dek = await a.page.evaluate(async (credId) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const login = await core.runLogin();
    if (login.credId !== credId) return "another passkey answered";
    const got = await core.fetchBlob(login.token);
    const dek = await c.unwrapDEK(c.unpackBlob(got.bytes).keys[credId], await c.kekFromPRF(login.prf));
    await c.openBlob(got.bytes, dek);
    return c.exportDEK(dek);
  }, credId);
  assert.equal(dek, a.dek);
}
// neverLeaves: what the passkey gave us is in no request and no storage.
export async function neverLeaves(a) {
  const raw = Buffer.from(a.prf);
  const forms = [raw.toString("latin1"), raw.toString("hex"), raw.toString("base64").replace(/=+$/, ""), raw.toString("base64url")];
  const kept = await a.page.evaluate(() => JSON.stringify([{ ...localStorage }, { ...sessionStorage }]));
  for (const f of forms) {
    assert.ok(!a.page.sent.some((s) => s.includes(f)), "the passkey's secret is in no request");
    assert.ok(!kept.includes(f), "nor in storage");
  }
}

// shot: what's on the card, light, dark, and as narrow as 400% zoom makes it.
export async function shot(a, name) {
  if (!shots) return;
  await sleep(450);
  for (const colorScheme of ["light", "dark"]) {
    await a.page.emulateMedia({ colorScheme });
    await a.page.locator("main.card").screenshot({ path: path.join(shots, `web-${name}-${colorScheme}.png`) });
  }
  await a.page.emulateMedia({ colorScheme: "light" });
  const was = a.page.viewportSize();
  await a.page.setViewportSize({ width: 320, height: 760 });
  const wide = await a.page.evaluate(() => [...document.querySelectorAll("main.card *")]
    .filter((e) => e.offsetParent && e.getBoundingClientRect().right > 320).map((e) => e.id || e.className || e.tagName));
  assert.deepEqual(wide, [], name + " fits 320 px");
  await a.page.setViewportSize(was);
}

// run: every case, three at a time, then the end of the process.
export async function run(cases) {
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
}
