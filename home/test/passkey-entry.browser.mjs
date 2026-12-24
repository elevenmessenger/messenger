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
import {
  AUTHENTICATOR, HOME, account, anotherManager, entryFor, locked, lockedOn, neverLeaves, opened, opensAlone, rows, signIn, signInOptions, sleep, startAdd, stored, untouched, usePhrase, run,
} from "./passkeyrig.mjs";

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

await run(cases);
