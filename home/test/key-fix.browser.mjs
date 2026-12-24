// 🤖 key-fix.browser.mjs: "Fix this" on a saved key that only signs in, what
// adding a key says when it did or didn't save, and what the locked screen says
// about a key that was tried. Not part of `npm test`; run it when any of those
// change:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/key-fix.browser.mjs /tmp/eleven-home [folder for screenshots]
//
// The rig is passkeyrig.mjs, the rules passkeyentry.test.mjs.
import assert from "node:assert/strict";
import {
  AUTHENTICATOR, account, anotherManager, entryFor, lockedOn, neverLeaves, opened, opensAlone, rows, run, shot, signIn,
  signInOptions, sleep, stored, untouched, locked,
} from "./passkeyrig.mjs";
import { LOCKOUT_COPY as COPY } from "../web/static/lockoutcopy.js";

const SIGNS_ONLY = "Signs you in, but can't unlock";
// openHere: signed in without the passkey, in a browser that opens the list. The
// passkey still has no key to it.
async function openHere(options = {}) {
  const a = await account({ device: true, ...options });
  await a.page.evaluate((token) => {
    localStorage.setItem("home_session", JSON.stringify({ token, method: "email" }));
    localStorage.setItem("home_session_expires", String(Date.now() + 3600e3));
  }, a.token);
  await a.page.reload();
  await opened(a);
  return a;
}
async function waysToUnlock(a) {
  await a.page.click("#account-menu-btn");
  await a.page.click("#open-devices");
  await a.page.waitForSelector("#wu-pm-list li");
}
const text = (a, id) => a.page.evaluate((id) => { const e = document.getElementById(id); return e.offsetParent ? e.textContent.trim() : ""; }, id);
const until = (a, id, words) => a.page.waitForFunction(([id, words]) => {
  const e = document.getElementById(id);
  return e.offsetParent && e.textContent.trim() === words;
}, [id, words]);
const focused = (a) => a.page.evaluate(() => document.activeElement.id);
const FIX = '[aria-label^="Fix this: "]:visible';
// asked: how many times the browser asked for the passkey from here on.
const countAsks = (a) => a.page.evaluate(() => {
  window.asked = 0;
  const get = navigator.credentials.get.bind(navigator.credentials);
  navigator.credentials.get = (o) => { window.asked++; return get(o); };
});

const cases = {
  "Fix this in Sign-in options": async () => {
    const a = await openHere();
    await signInOptions(a);
    const row = a.page.locator('#methods li[data-key^="passkey/"]');
    assert.match(await row.textContent(), new RegExp(SIGNS_ONLY));
    await shot(a, "signin-options-new");
    assert.equal(await a.page.getAttribute(FIX, "aria-label"), "Fix this: Passkey");
    await a.page.click(FIX);
    await until(a, "key-fix-title", COPY["keyfix.title"]);
    assert.equal(await focused(a), "key-fix-title", "the heading, never a button a stray Return could press");
    assert.equal(await text(a, "key-fix-line"), COPY["keyfix.line"]);
    await shot(a, "keyfix");
    await a.page.click("#key-fix-go");
    await until(a, "methods-status", COPY["keyfix.done"]);
    assert.ok(!(await row.textContent()).includes(SIGNS_ONLY));
    assert.equal(await a.page.locator(FIX).count(), 0);
    await shot(a, "signin-options-worked");
    await opensAlone(a);
    await neverLeaves(a);
    return a;
  },
  "Fix this in Ways to unlock, by keyboard, and back again first": async () => {
    const a = await openHere();
    await waysToUnlock(a);
    await shot(a, "ways-new");
    await a.page.focus(FIX);
    await a.page.keyboard.press("Enter");
    await until(a, "key-fix-title", COPY["keyfix.title"]);
    await a.page.keyboard.press("Enter"); // on the heading: nothing happens
    await a.page.click("#key-fix-no");
    await a.page.waitForSelector("#devices:not(.hidden)");
    assert.equal(await text(a, "wu-pm-status"), "");
    assert.equal((await stored(a))[a.credId], undefined);
    await a.page.click(FIX);
    await a.page.focus("#key-fix-go");
    await a.page.keyboard.press("Enter");
    await until(a, "wu-pm-status", COPY["keyfix.done"]);
    assert.match(await text(a, "wu-pm-list"), /Opens your spaces/);
    await opensAlone(a);
    return a;
  },
  "Ways to unlock while the list is locked: the phrase is there, and nothing that needs it open": async () => {
    const a = await account();
    await signIn(a);
    await locked(a);
    await waysToUnlock(a);
    assert.match(await text(a, "wu-phrase-list"), /Opens your spaces on any device\.$/);
    assert.match(await text(a, "wu-pm-list"), new RegExp(SIGNS_ONLY + "$"));
    for (const id of ["wu-phrase-go", "devices-add"]) assert.equal(await a.page.locator("#" + id).isVisible(), false, id);
    assert.equal(await a.page.locator(FIX).count(), 0);
    return a;
  },
  "it didn't save: Try again saves it without asking for the key twice": async () => {
    const a = await openHere();
    await signInOptions(a);
    await a.page.click(FIX);
    await countAsks(a);
    await a.ctx.route("**/api/blob", (r) => r.abort());
    await a.page.click("#key-fix-go");
    await until(a, "key-fix-status", COPY["keyfix.failed"]);
    assert.equal(await text(a, "key-fix-go"), "Try again");
    await shot(a, "keyfix-failed");
    await a.page.click("#key-fix-go"); // still offline: the same answer
    await a.page.waitForSelector("#key-fix-go:not([disabled])");
    assert.equal(await text(a, "key-fix-status"), COPY["keyfix.failed"]);
    await a.ctx.unroute("**/api/blob");
    await a.page.click("#key-fix-go");
    await until(a, "methods-status", COPY["keyfix.done"]);
    assert.equal(await a.page.evaluate(() => window.asked), 1);
    await opensAlone(a);
    return a;
  },
  "a password manager that can't do it: a phrase instead": async () => {
    const a = await openHere();
    const { credentials: [cred] } = await a.cdp.send("WebAuthn.getCredentials", { authenticatorId: a.authenticatorId });
    await a.cdp.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId: a.authenticatorId });
    const plain = await a.cdp.send("WebAuthn.addVirtualAuthenticator", { options: { ...AUTHENTICATOR, hasPrf: false } });
    await a.cdp.send("WebAuthn.addCredential", { authenticatorId: plain.authenticatorId, credential: cred });
    await signInOptions(a);
    await a.page.click(FIX);
    await a.page.click("#key-fix-go");
    await until(a, "key-fix-line", "Your password manager can sign you in, but it can't unlock your spaces. Make a phrase to do that.");
    assert.equal(await text(a, "key-fix-go"), "Make a phrase");
    await shot(a, "keyfix-cant");
    await a.page.click("#key-fix-go");
    await a.page.waitForSelector("#key-fix", { state: "hidden" });
    await untouched(a);
    return a;
  },
  "putting the browser's own sheet away says nothing": async () => {
    const a = await openHere();
    await signInOptions(a);
    await a.page.click(FIX);
    await a.page.evaluate(() => { navigator.credentials.get = async () => { throw new DOMException("no", "NotAllowedError"); }; });
    await a.page.click("#key-fix-go");
    await sleep(200);
    assert.deepEqual([await text(a, "key-fix-status"), await text(a, "key-fix-go")], ["", "Use this key"]);
    await untouched(a);
    return a;
  },
  "a key with an entry that doesn't open here is never offered a fix": async () => {
    const a = await openHere({ mismatch: true });
    await signInOptions(a);
    assert.equal(await a.page.locator(FIX).count(), 0);
    await untouched(a);
    return a;
  },
  "adding a key from Ways to unlock says it's added only when it saved": async () => {
    const a = await account({ device: true });
    await signIn(a); // a moment ago, so no confirm step; and this one gets its entry
    await opened(a);
    await entryFor(a, a.credId);
    await waysToUnlock(a);
    await anotherManager(a);
    await a.page.click("#devices-add");
    await a.page.click("#methods-passkey-create");
    await until(a, "wu-pm-status", COPY["ways.added"]);
    await shot(a, "ways-added");
    const before = Object.keys(await stored(a)).length;
    await anotherManager(a);
    await a.page.click("#devices-add");
    await a.ctx.route("**/api/blob", (r) => r.abort());
    await a.page.click("#methods-passkey-create");
    await until(a, "wu-pm-status", COPY["ways.addedNotYet"]);
    await a.page.waitForFunction((words) => document.getElementById("wu-pm-list").textContent.includes(words), SIGNS_ONLY);
    await shot(a, "ways-added-not-yet");
    await a.ctx.unroute("**/api/blob");
    assert.equal(Object.keys(await stored(a)).length, before);
    await a.page.click("#devices-back"); // "go back to your spaces and we'll try again"
    for (let t = 0; t < 40 && Object.keys(await stored(a)).length === before; t++) await sleep(100);
    assert.equal(Object.keys(await stored(a)).length, before + 1);
    return a;
  },
  "locked: a key that only signs in": async () => {
    const a = await account();
    await signIn(a);
    await lockedOn(a, "Unlock from another device", "Use your phrase or another way");
    assert.equal(await text(a, "locked-line"), COPY["locked.why.noKey"]);
    await shot(a, "locked-nokey");
    await a.page.reload();
    await until(a, "locked-line", COPY["locked.why.noKey"]);
    return a;
  },
  "locked: a key that doesn't open here": async () => {
    const a = await account({ mismatch: true });
    await signIn(a);
    await until(a, "locked-line", COPY["locked.why.wrongKey"]);
    await shot(a, "locked-wrongkey");
    await a.page.click("#locked-link");
    await a.page.waitForSelector("#out-passkey:visible");
    assert.ok((await rows(a)).includes("out-passkey"));
    assert.match(await a.page.textContent("#out-passkey"), new RegExp(COPY["out.key.tried"].replace(".", "\\.")));
    await shot(a, "other-ways-tried");
    await untouched(a);
    return a;
  },
};

await run(cases);
