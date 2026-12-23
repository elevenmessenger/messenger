// 🤖 passkey-entry.browser.mjs: a passkey that signed someone in, but had no key
// to their saved list, gets one as soon as the list is open here. In a real
// browser, against a real home server. Not part of `npm test`; run it when the
// passkey ceremonies or the saved list's keys change:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/passkey-entry.browser.mjs /tmp/eleven-home
//
// Every case that adds a key ends by proving it: the passkey is used on its own,
// from here, to open the saved list. The rest are about a key that's there but
// that this browser can't use: some password managers derive a different one in
// each app. That is never replaced, and never an error: the other ways in are.
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
// The rules themselves: passkeyentry.test.mjs and lockedscreen.test.mjs.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node home/test/passkey-entry.browser.mjs <home binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const HOME = `http://localhost:${port}`;
const dir = mkdtempSync(path.join(tmpdir(), "eleven-entry-"));
const server = spawn(bin, ["-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" });
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const PHRASE = "correct-horse-battery-staple-orbit-velvet-lantern";
const AUTHENTICATOR = { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true,
  hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true };

// account: signed out here, with a passkey that has no key to the saved list.
// The list opens with a phrase, on another device unless `elsewhere` is off, and,
// with `device`, with this browser's own key. `mismatch`: the passkey has a key,
// made where it derives differently, so it opens nothing here.
async function account({ device = false, elsewhere = true, mismatch = false } = {}) {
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
    body.anchors = [...(body.anchors || []), { kind: "phrase", id: "phrase" }];
    await route.fulfill({ response: r, json: body });
  });
  await page.goto(HOME);
  const made = await page.evaluate(async ([device, elsewhere, mismatch, words]) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const p = await import("/static/phrase.js"), d = await import("/static/devicekey.js");
    const one = await core.runRegister();
    const dek = await c.generateDEK();
    let list = { obj: { v: 1, servers: [{ url: "https://a.test", name: "The Commons" }] },
      keys: { "phrase/v1": await p.wrapDEKForPhrase(dek, (await p.derivePhrase(words)).kek) } };
    if (elsewhere) list.keys["device/BBBBBBBBBBBBBBBBBBBBBB"] = "someone else's";
    if (mismatch) list.keys[one.credId] = await c.wrapDEK(dek, await c.kekFromPRF(new Uint8Array(32).fill(9)));
    if (device) {
      const mine = await d.ensureDevice();
      await d.trustDEK(mine, dek);
      list = d.withDeviceWrap(list, { id: mine.id, label: mine.label, pub: mine.pub, added: 1 }, await d.wrapDEKForDevice(dek, mine.pub));
    }
    await core.putBlob(one.token, await c.sealBlob(list.obj, dek, list.keys), "0");
    localStorage.setItem("home_last_signin", "passkey");
    return { token: one.token, credId: one.credId, dek: await c.exportDEK(dek), keys: list.keys, prf: [...new Uint8Array(one.prf)] };
  }, [device, elsewhere, mismatch, PHRASE]);
  await page.reload();
  return { ctx, page, cdp, authenticatorId, ...made };
}

// ---- what the person does ------------------------------------------------------

const signIn = (a) => a.page.click("#signin");
const locked = (a) => a.page.waitForSelector("#vault-sealed:not(.hidden) #locked-go");
const opened = async (a) => {
  await a.page.waitForFunction(() => { const e = document.getElementById("spaces"); return e.offsetParent && e.textContent.includes("The Commons"); });
};
async function usePhrase(a) {
  await a.page.click("#locked-link");
  await a.page.click("#out-phrase");
  await a.page.waitForSelector("#sealed-phrase-slot:not(.hidden) input, #sealed-phrase-slot:not(.hidden) textarea");
  await a.page.keyboard.type(PHRASE);
  await a.page.keyboard.press("Enter");
  await opened(a);
}
async function signInOptions(a) {
  await a.page.click("#account-menu-btn");
  await a.page.click("#how-signin");
  await a.page.waitForSelector('#methods li[data-key^="passkey/"]');
}
async function startAdd(a) {
  await a.page.click('#methods li[data-key^="passkey/"] .icon-kebab');
  await a.page.click('[aria-label="Add another Passkey"]:visible');
}
// anotherManager: the browser won't save two passkeys for one account in one
// password manager, so the next one goes in a new one.
async function anotherManager(a) {
  await a.cdp.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId: a.authenticatorId });
  await a.cdp.send("WebAuthn.addVirtualAuthenticator", { options: AUTHENTICATOR });
}

// lockedOn: the locked screen, settled on this button and this link.
async function lockedOn(a, button, link) {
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
const rows = (a) => a.page.$$eval("#no-device button[id]", (all) => all.filter((e) => e.offsetParent).map((e) => e.id));
// untouched: the saved list has the keys it had, and maybe this browser's own.
async function untouched(a) {
  await sleep(700); // anything quiet has had its chance
  const keys = await stored(a);
  for (const [name, wrap] of Object.entries(a.keys)) assert.equal(keys[name], wrap, "as it was: " + name);
}

// ---- what must be true afterwards ------------------------------------------------

const stored = (a) => a.page.evaluate(async (token) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  return c.unpackBlob((await core.fetchBlob(token)).bytes).keys;
}, a.token);
async function entryFor(a, credId, ms = 4000) {
  for (let t = 0; ; t += 100) {
    const keys = await stored(a);
    if (keys[credId]) return keys;
    if (t >= ms) return null;
    await sleep(100);
  }
}
// opensAlone: the passkey in the browser's manager opens the list by itself.
async function opensAlone(a, credId = a.credId) {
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
async function neverLeaves(a) {
  const raw = Buffer.from(a.prf);
  const forms = [raw.toString("latin1"), raw.toString("hex"), raw.toString("base64").replace(/=+$/, ""), raw.toString("base64url")];
  const kept = await a.page.evaluate(() => JSON.stringify([{ ...localStorage }, { ...sessionStorage }]));
  for (const f of forms) {
    assert.ok(!a.page.sent.some((s) => s.includes(f)), "the passkey's secret is in no request");
    assert.ok(!kept.includes(f), "nor in storage");
  }
}

const cases = {
  "signing in where this browser opens the list": async () => {
    const a = await account({ device: true });
    await signIn(a);
    await opened(a);
    await opensAlone(a);
    await neverLeaves(a);
    return a;
  },
  "signing in to a locked list, then unlocking with the phrase": async () => {
    const a = await account();
    await signIn(a);
    await locked(a);
    assert.equal((await stored(a))[a.credId], undefined, "nothing to add while it's locked");
    await usePhrase(a);
    await opensAlone(a);
    await neverLeaves(a);
    return a;
  },
  "confirming it's you, with the list open": async () => {
    const a = await account({ device: true });
    // Signed in another way, so the confirm step is the passkey's first use here.
    await a.page.evaluate((token) => {
      localStorage.setItem("home_session", JSON.stringify({ token, method: "email" }));
      localStorage.setItem("home_session_expires", String(Date.now() + 3600e3));
    }, a.token);
    await a.page.reload();
    await opened(a);
    await signInOptions(a);
    await startAdd(a);
    await a.page.click("#methods-confirm-passkey");
    await a.page.waitForSelector("#methods-passkey:not(.hidden)");
    await opensAlone(a);
    await neverLeaves(a);
    return a;
  },
  "a passkey added while locked, then the phrase": async () => {
    const a = await account();
    await signIn(a);
    await locked(a);
    await signInOptions(a);
    await startAdd(a); // the sign-in was a moment ago: no confirm step
    await anotherManager(a);
    await a.page.click("#methods-passkey-create");
    await a.page.waitForFunction(() => document.getElementById("methods-status").textContent.startsWith("Passkey added"));
    const ids = await a.page.evaluate(async () => {
      const r = await fetch("/api/anchors", { headers: { Authorization: "Bearer " + sessionStorage.getItem("home_token") } });
      return (await r.json()).anchors.filter((x) => x.kind === "passkey").map((x) => x.id);
    });
    const added = ids.find((id) => id !== a.credId);
    await a.page.click("#methods-back");
    await locked(a);
    await usePhrase(a);
    assert.ok(await entryFor(a, a.credId), "the one they signed in with, too");
    await opensAlone(a, added);
    return a;
  },
  "home can't be reached as a passkey is added: it's saved when the list next shows": async () => {
    const a = await account({ device: true });
    await signIn(a);
    await opened(a);
    await entryFor(a, a.credId, 1500);
    await signInOptions(a);
    await startAdd(a);
    await anotherManager(a);
    await a.ctx.route("**/api/blob", (r) => r.abort());
    await a.page.click("#methods-passkey-create");
    await a.page.waitForFunction(() => document.getElementById("methods-status").textContent.startsWith("Passkey added"));
    await a.ctx.unroute("**/api/blob");
    const added = await a.page.evaluate(async (old) => {
      const r = await fetch("/api/anchors", { headers: { Authorization: "Bearer " + sessionStorage.getItem("home_token") } });
      return (await r.json()).anchors.find((x) => x.kind === "passkey" && x.id !== old).id;
    }, a.credId);
    await a.page.click("#methods-back");
    await opened(a);
    await opensAlone(a, added);
    return a;
  },
  "a passkey taken off the account before the list opens gets nothing": async () => {
    const a = await account();
    await signIn(a);
    await locked(a);
    // Elsewhere: another passkey is added, and this one is removed.
    await anotherManager(a);
    const left = await a.page.evaluate(async (credId) => {
      const core = await import("/static/backup-core.js");
      const token = sessionStorage.getItem("home_token");
      const proof = (await import("/static/homemethods.js")).freshProof();
      const begin = await core.apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } });
      const reg = await core.runRegister(begin);
      const r = await fetch("/api/anchors/passkey/" + credId, { method: "DELETE", headers: { "X-Ceremony-Proof": reg.proof } });
      const now = await (await fetch("/api/anchors", { headers: { Authorization: "Bearer " + token } })).json();
      return { ok: r.ok, still: now.anchors.some((x) => x.id === credId) };
    }, a.credId);
    assert.deepEqual(left, { ok: true, still: false });
    await usePhrase(a);
    await sleep(1500);
    assert.equal((await stored({ ...a, token: await a.page.evaluate(() => sessionStorage.getItem("home_token")) }))[a.credId], undefined);
    return a;
  },
  "a key that doesn't open here: signed in, locked, and the passkey no longer leads": async () => {
    const a = await account({ mismatch: true });
    await signIn(a);
    await lockedOn(a, "Unlock from another device", "Use your phrase or another way");
    await a.page.click("#locked-link");
    await a.page.waitForSelector("#out-passkey:visible");
    assert.ok((await rows(a)).includes("out-phrase"));
    await a.page.click("#out-passkey"); // still theirs to try again: the same answer
    await lockedOn(a, "Unlock from another device", "Use your phrase or another way");
    await a.page.reload();
    await lockedOn(a, "Unlock from another device", "Use your phrase or another way");
    await usePhrase(a);
    await untouched(a);
    await neverLeaves(a);
    return a;
  },
  "the same, signed in another way first: the passkey leads until it's been tried": async () => {
    const a = await account({ mismatch: true });
    await a.page.evaluate((token) => {
      localStorage.setItem("home_session", JSON.stringify({ token, method: "email" }));
      localStorage.setItem("home_session_expires", String(Date.now() + 3600e3));
    }, a.token);
    await a.page.reload();
    await lockedOn(a, "Unlock with your passkey", "Other ways to unlock");
    await a.page.focus("#locked-go");
    await a.page.keyboard.press("Enter");
    await lockedOn(a, "Unlock from another device", "Use your phrase or another way");
    assert.equal(await a.page.evaluate(() => document.activeElement.id), "locked-go", "the keyboard stays on the button");
    // Signing out ends it: the next sign-in here starts afresh.
    await a.page.click("#locked-link");
    await a.page.click("#out-account");
    await a.page.waitForSelector("#signed-out:not(.hidden)");
    assert.equal(await a.page.evaluate(() => sessionStorage.getItem("home_tried")), null);
    await untouched(a);
    return a;
  },
  "a key that doesn't open here, and no other device: the phrase leads": async () => {
    const a = await account({ mismatch: true, elsewhere: false });
    await signIn(a);
    await lockedOn(a, "Use your sign-in phrase", "Other ways to unlock");
    await a.page.click("#locked-link");
    await a.page.waitForSelector("#out-passkey:visible");
    assert.ok(!(await rows(a)).includes("out-fresh"), "the passkey opens the list somewhere: not the time to start fresh");
    await a.page.click("#out-back");
    await untouched(a);
    return a;
  },
  "a key that doesn't open here, in a browser that opens the list itself": async () => {
    const a = await account({ mismatch: true, device: true });
    await signIn(a);
    await opened(a);
    await untouched(a);
    return a;
  },
  "a key that doesn't open here, on the way to join a space": async () => {
    const a = await account({ mismatch: true });
    await a.page.goto(HOME + "/?join#joinret=" + encodeURIComponent(HOME + "/join/abc") + "&jn=Northwind");
    await signIn(a);
    await a.page.waitForSelector("#join-key-step:not(.hidden)");
    await a.page.waitForSelector("#join-key-go", { state: "hidden" });
    assert.ok(await a.page.isVisible("#join-key-phrase"));
    await a.page.click("#join-key-approve");
    await a.page.click("#locked-link");
    await a.page.waitForSelector("#out-passkey:visible");
    await untouched(a);
    return a;
  },
  "a passkey that can only sign in with this browser, though it has a key": async () => {
    const a = await account({ mismatch: true });
    // The same passkey, in a password manager that can't unlock with it.
    const { credentials: [cred] } = await a.cdp.send("WebAuthn.getCredentials", { authenticatorId: a.authenticatorId });
    await a.cdp.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId: a.authenticatorId });
    const plain = await a.cdp.send("WebAuthn.addVirtualAuthenticator", { options: { ...AUTHENTICATOR, hasPrf: false } });
    await a.cdp.send("WebAuthn.addCredential", { authenticatorId: plain.authenticatorId, credential: cred });
    await signIn(a);
    await lockedOn(a, "Unlock from another device", "Use your phrase or another way");
    await untouched(a);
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
