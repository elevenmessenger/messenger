// 🤖 fresh-key.browser.mjs: starting fresh after a saved key was tried and didn't
// open the list here, and that same key bringing the old spaces back where it
// does work. In a real browser, against a real home server. Not part of
// `npm test`; run it when Start fresh, or what is held for 30 days, changes:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/fresh-key.browser.mjs /tmp/eleven-home [folder for screenshots]
//
// The rules are heldlist.test.mjs and lockedout.test.mjs; that home deletes the
// old list after 30 days, and shows it to nobody else, is startfresh_test.go.
import assert from "node:assert/strict";
import { account, lockedOn, neverLeaves, rows, run, shot, signIn, sleep, stored } from "./passkeyrig.mjs";
import { LOCKOUT_COPY as COPY } from "../web/static/lockoutcopy.js";

const focused = (a) => a.page.evaluate(() => document.activeElement.id);
const shown = (a, id) => a.page.evaluate((id) => { const e = document.getElementById(id); return e.offsetParent ? e.textContent.trim() : ""; }, id);
const until = (a, id, words) => a.page.waitForFunction(([id, words]) => {
  const e = document.getElementById(id);
  return e.offsetParent && e.textContent.includes(words);
}, [id, words]);

// tried: an account whose saved key opens its list, in a browser where the
// password manager answers differently. It has been used here once.
async function tried(options = {}) {
  const a = await account({ works: true, phrase: false, ...options });
  await a.ctx.addInitScript(() => {
    const get = navigator.credentials.get.bind(navigator.credentials);
    navigator.credentials.get = async (o) => {
      const c = await get(o);
      const r = c.getClientExtensionResults();
      if (localStorage.getItem("test_differs") && r.prf && r.prf.results) {
        const first = new Uint8Array(r.prf.results.first).map((b) => b ^ 255).buffer;
        c.getClientExtensionResults = () => ({ ...r, prf: { ...r.prf, results: { first } } });
      }
      return c;
    };
  });
  await a.page.evaluate(() => localStorage.setItem("test_differs", "1"));
  await a.page.reload();
  await signIn(a);
  return a;
}
// toFresh: from the locked screen to "Start fresh?".
async function toFresh(a) {
  await a.page.click("#locked-link");
  await a.page.waitForSelector("#out-fresh:not(.hidden)");
  await a.page.click("#out-fresh");
  await until(a, "fresh-title", COPY["fresh.title"]);
}
async function startFresh(a) {
  await toFresh(a);
  await a.page.click("#fresh-go");
  await a.page.click("#phrase-card .pc-actions button:not(.passkey-link)");
  a.phrase = (await a.page.textContent("#phrase-card .pc-readout")).trim();
  await a.page.check("#phrase-card input[type=checkbox]");
  await a.page.click('#phrase-card button[type="submit"]');
  await until(a, "fresh-done", COPY["fresh.done"]);
}
// listed: what the saved list has in it, as home has it, opened here.
const listed = (a) => a.page.evaluate(async () => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  const s = await import("/static/homestate.js");
  return (await c.openBlob((await core.fetchBlob(s.state.token)).bytes, s.dekKey)).obj.servers.map((x) => x.name);
});
// joined: a space joined since, saved the way another device does.
const joined = (a, name) => a.page.evaluate(async (name) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  const s = await import("/static/homestate.js");
  const got = await core.fetchBlob(s.state.token), now = await c.openBlob(got.bytes, s.dekKey);
  now.obj.servers.push({ url: `https://${name.toLowerCase()}.test`, name });
  await core.putBlob(s.state.token, await c.sealBlob(now.obj, s.dekKey, now.keys), got.version);
}, name);
// rewrite: the saved list as another device leaves it, opened with this key.
const rewrite = (a, dek, next) => a.page.evaluate(async ([token, dek, next]) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  const got = await core.fetchBlob(token), key = await c.importDEK(dek), now = await c.openBlob(got.bytes, key);
  await core.putBlob(token, await c.sealBlob({ ...now.obj, ...next }, key, now.keys), got.version);
}, [a.token, dek, next]);
const entries = (a, dek) => a.page.evaluate(async ([token, dek]) => {
  const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
  return (await c.openBlob((await core.fetchBlob(token)).bytes, await c.importDEK(dek))).obj.servers;
}, [a.token, dek]);
const dekOf = (a) => a.page.evaluate(async () => (await import("/static/homestate.js")).state.dek);
// anotherBrowser: one that knows nothing yet, with the same saved key. `differs`:
// its password manager answers like the first one's did.
async function anotherBrowser(a, { differs = false } = {}) {
  await a.page.evaluate(async (differs) => {
    localStorage.clear();
    sessionStorage.clear();
    for (const d of await indexedDB.databases()) indexedDB.deleteDatabase(d.name);
    localStorage.setItem("home_last_signin", "passkey");
    if (differs) localStorage.setItem("test_differs", "1");
  }, differs);
  await a.page.reload();
}
async function unlock(a, words) {
  await until(a, "locked-link", COPY["locked.phrase"]);
  await a.page.click("#locked-link");
  await a.page.click("#out-phrase");
  await a.page.waitForSelector("#sealed-phrase-slot:not(.hidden) input");
  await a.page.keyboard.type(words);
  await a.page.keyboard.press("Enter");
}
const spaces = async (a, ...names) => {
  for (const n of names) await until(a, "spaces", n);
};

// combining: this person's other account, which started fresh and still has an old
// list with home that this browser's key opens. Its sign-in is proved, and the
// combine step is open in this account's page. `since`: what it has joined since.
// `meanwhile`: this account's list is saved somewhere else just before the combine.
async function combining(a, { since = ["Since then"], meanwhile = false } = {}) {
  await a.page.evaluate(async ([since, meanwhile]) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const p = await import("/static/phrase.js"), d = await import("/static/devicekey.js");
    const s = await import("/static/homestate.js"), m = await import("/static/homemethods.js");
    const { freshList } = await import("/static/lockedout.js");
    const space = (name) => ({ url: `https://${name.toLowerCase().replace(/ /g, "-")}.test`, name, credentials: { token: "t", userPub: "p", userPriv: "k" } });
    m.noteProof((await core.runLogin()).proof); // while there's only one passkey to pick
    const other = await core.runRegister(), mine = s.device; // which remembers the keys it has had
    const locked = async (obj) => {
      const dek = await c.generateDEK();
      await d.trustDEK(mine, dek);
      const list = d.withDeviceWrap({ obj, keys: {} }, { id: mine.id, label: mine.label, pub: mine.pub, added: 1 }, await d.wrapDEKForDevice(dek, mine.pub));
      return c.sealBlob(list.obj, dek, list.keys);
    };
    const version = await core.putBlob(other.token, await locked({ v: 1, servers: [space("Old friends")] }), "0");
    const registerer = await (await import("/static/phraseauth.js")).phraseRegisterer(await p.derivePhrase("another-phrase-of-seven-words-for-" + other.credId));
    await registerer.register({ token: other.token, proof: other.proof, fresh: true, ifMatch: version,
      blob: await locked({ ...freshList(Date.now()), servers: since.map(space) }) });
    if (meanwhile) {
      const got = await core.fetchBlob(s.state.token), now = await c.openBlob(got.bytes, s.dekKey);
      now.obj.servers.push(space("Meanwhile"));
      await core.putBlob(s.state.token, await c.sealBlob(now.obj, s.dekKey, now.keys), got.version);
    }
    s.setCombine({ kind: "email", email: "", absorbedToken: other.token, absorbedProof: other.proof, absorbedExpires: Date.now() + 240e3 });
    (await import("/static/homecombine.js")).openCombineStep();
  }, [since, meanwhile]);
  await a.page.waitForSelector("#combine-skip:not(.hidden)");
}
const eventually = async (read, want) => {
  let got;
  for (let t = 0; t < 60; t++) { got = await read(); if (JSON.stringify(got) === JSON.stringify(want)) return; await sleep(100); }
  assert.deepEqual(got, want);
};

const cases = {
  "started fresh, then the key brings the old spaces back where it works": async () => {
    const a = await tried();
    await lockedOn(a, "Unlock from another device", "Other ways to unlock");
    await until(a, "vault-sealed", COPY["locked.why.wrongKey"]);
    await toFresh(a);
    assert.equal(await focused(a), "fresh-title", "the heading, never a button a stray Return could press");
    assert.equal(await shown(a, "fresh-key"), COPY["fresh.key"]);
    assert.equal(await shown(a, "fresh-lost"), "", "there's no phrase to lose");
    await a.page.keyboard.press("Enter");
    await sleep(200);
    assert.equal(await shown(a, "fresh-title"), COPY["fresh.title"], "Return does nothing here");
    await shot(a, "fresh-tried");
    await a.page.click("#fresh-no");
    assert.ok((await rows(a)).includes("out-fresh"));
    assert.ok((await rows(a)).includes("out-passkey"), "the key stays in the sheet");
    await shot(a, "sheet-tried");
    await a.page.click("#out-back");
    await startFresh(a);
    await sleep(700);
    assert.deepEqual(await listed(a), []);
    assert.equal((await stored(a))[a.credId], undefined, "a key that answered wrongly here isn't added by itself");
    await joined(a, "Book club");

    await anotherBrowser(a);
    await signIn(a);
    await until(a, "vault-sealed", COPY["locked.why.noKey"]);
    await unlock(a, a.phrase);
    await spaces(a, "Book club", "The Commons");
    await until(a, "vault-status", COPY["fresh.back.one"]);
    await shot(a, "fresh-back");
    assert.deepEqual(await listed(a), ["Book club", "The Commons"]);
    assert.ok((await stored(a))[a.credId], "and the key opens the new list from now on");
    await neverLeaves(a);
    return a;
  },
  "a key that answers differently brings nothing back": async () => {
    const a = await tried();
    await startFresh(a);
    await joined(a, "Book club");
    await anotherBrowser(a, { differs: true });
    await signIn(a);
    await unlock(a, a.phrase);
    await spaces(a, "Book club");
    await sleep(900);
    assert.deepEqual(await listed(a), ["Book club"]);
    return a;
  },
  "another account's key brings nothing back, and its own list is left alone": async () => {
    const a = await tried();
    await startFresh(a);
    const b = await account({ works: true, phrase: false });
    const held = (x) => x.page.evaluate(async (token) => (await (await fetch("/api/blob/held", { headers: { Authorization: "Bearer " + token } })).json()).held.length, x.token);
    assert.deepEqual([await held(a), await held(b)], [1, 0]);
    await signIn(b);
    await spaces(b, "The Commons");
    await sleep(700);
    assert.deepEqual(await listed(b), ["The Commons"]);
    assert.deepEqual(await listed(a), []);
    await b.ctx.close();
    return a;
  },
  "home out of reach at first: the next sign-in with the key does it": async () => {
    const a = await tried();
    await startFresh(a);
    await anotherBrowser(a);
    await a.page.route("**/api/blob/held", (r) => r.abort());
    await signIn(a);
    await unlock(a, a.phrase);
    for (let t = 0; t < 40 && !(await stored(a))[a.credId]; t++) await sleep(100);
    assert.deepEqual(await listed(a), []);
    await a.page.unroute("**/api/blob/held");
    await anotherBrowser(a);
    await signIn(a); // it opens the new list by itself now
    await spaces(a, "The Commons");
    assert.deepEqual(await listed(a), ["The Commons"]);
    return a;
  },
  "after 30 days nothing is asked for": async () => {
    const a = await tried();
    await startFresh(a);
    await anotherBrowser(a);
    await a.ctx.addInitScript(() => { const now = Date.now.bind(Date); Date.now = () => now() + 30 * 24 * 3600e3 + 1000; });
    await a.page.reload();
    a.page.sent.length = 0;
    await signIn(a);
    await unlock(a, a.phrase);
    await until(a, "fresh-rejoin", COPY["fresh.rejoin"]);
    await sleep(700);
    assert.deepEqual(await listed(a), []);
    assert.ok(!a.page.sent.some((s) => s.includes("/api/blob/held")));
    return a;
  },
  "a bare address gets its key back, and a space removed meanwhile stays removed": async () => {
    const a = await tried();
    const key = (n) => ({ token: "t" + n, userPub: "p" + n, userPriv: "k" + n });
    const commons = { url: "https://a.test", name: "The Commons", credentials: key(1) };
    const allotment = { url: "https://b.test", name: "Allotment", credentials: key(2) };
    await rewrite(a, a.dek, { servers: [commons, allotment] });
    await startFresh(a);
    const dek = await dekOf(a);
    await rewrite(a, dek, { servers: [{ url: commons.url, name: "Our commons", starred: true, setup: commons.url + "/join/setup#x", setupAt: 1 }] });
    await anotherBrowser(a);
    await a.page.route("**/api/blob/held", (r) => r.abort());
    await signIn(a);
    await unlock(a, a.phrase);
    await spaces(a, "Our commons");
    for (let t = 0; t < 40 && !(await stored(a))[a.credId]; t++) await sleep(100);
    // This page has the list open while a space is taken off it somewhere else.
    await rewrite(a, dek, { removed: [{ url: allotment.url, ts: Date.now() }] });
    await a.page.unroute("**/api/blob/held");
    await a.page.click("#account-menu-btn");
    await a.page.click("#open-devices");
    await a.page.click("#devices-back"); // the list shows again, and the key is tried again
    await until(a, "vault-status", COPY["fresh.back.one"]);
    const back = { ...commons, name: "Our commons" };
    assert.deepEqual(await entries(a, dek), [{ ...back, starred: true }]);
    await a.page.click("#spaces .star"); // and this page's next save says the same
    for (let t = 0; t < 40 && (await entries(a, dek)).some((s) => s.starred); t++) await sleep(100);
    assert.deepEqual(await entries(a, dek), [back]);
    return a;
  },
  "combining with an account that started fresh: its old spaces come too": async () => {
    const a = await account({ device: true });
    await signIn(a);
    await spaces(a, "The Commons");
    await combining(a, { meanwhile: true });
    await a.page.click("#combine-unlock");
    await eventually(async () => (await listed(a)).sort(), ["Meanwhile", "Old friends", "Since then", "The Commons"]);
    return a;
  },
  "combining without its spaces: what home was holding still comes": async () => {
    const a = await account({ device: true });
    await signIn(a);
    await spaces(a, "The Commons");
    await combining(a);
    await a.page.click("#combine-skip");
    await a.page.click("#combine-skip-yes");
    await eventually(async () => (await listed(a)).sort(), ["Old friends", "The Commons"]);
    return a;
  },
  "with a phrase too, both warnings show, the key's first": async () => {
    const a = await tried({ phrase: true });
    await toFresh(a);
    assert.equal(await shown(a, "fresh-key"), COPY["fresh.key"]);
    assert.equal(await shown(a, "fresh-lost"), COPY["fresh.lost"]);
    await shot(a, "fresh-tried-phrase");
    return a;
  },
};
await run(cases);
