// 🤖 two-keys.browser.mjs: saving a space over a different key. In a real
// browser, with the page's own connection rules on, against a real home and
// made-up spaces that answer as each case needs. Not part of `npm test`; run it
// when that question, enroll.js or home's page rules change:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> node home/test/two-keys.browser.mjs /tmp/eleven-home
//
// LCHAT_CHROMIUM names a browser to use when Playwright's own isn't installed.
// LCHAT_SHOTS=<folder> keeps pictures; ONLY=<words> runs the cases with those
// words in their name. The rules themselves: twokeys.test.mjs. Against a real
// space: own-token.browser.mjs.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { wordsFor } from "../web/static/twokeys.js";

const [bin] = process.argv.slice(2);
if (!bin) { console.error("usage: node home/test/two-keys.browser.mjs <home binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});
const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const HOME = `http://localhost:${port}`, CHOIR = "https://choir.test";
const dir = mkdtempSync(path.join(tmpdir(), "eleven-two-keys-"));
// The shell keeps home running until this script's end of the pipe closes, then
// stops it and removes its folder. That happens however the script ends: done,
// crashed, stopped or killed.
const server = spawn("/bin/sh", ["-c", `trap : INT TERM HUP; dir=$1; shift; "$@" & home=$!; cat > /dev/null; kill $home; wait $home; rm -rf "$dir"`,
  "sh", dir, bin, "-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: ["pipe", "ignore", "ignore"] });
const gone = once(server, "exit");
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const key = (who) => ({ token: "t-" + who, userPub: "p-" + who, userPriv: "k-" + who, name: "Sam" });
const saved = (more) => ({ url: CHOIR, name: "Choir", starred: true, credentials: key("old"), ...more });
const YES = { status: 200, json: { user_id: "u1" } }, NO = { status: 403, json: { error: "not a member" } };
const words = (which, entry = saved()) => wordsFor(which, entry);

// visit: signed in at home with `list`, and a space's save page opened with
// `entry`. answers: what the space says of each token; a missing one never
// answers. sent: everything the browser asked of anyone, once the page is open.
async function visit({ list = [saved()], entry = {}, payload = {}, answers = {}, context = {}, raw } = {}) {
  const ctx = await browser.newContext(context), page = await ctx.newPage(), cdp = await ctx.newCDPSession(page);
  page.setDefaultTimeout(8000);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal",
    hasResidentKey: true, hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true } });
  await page.goto(HOME + "/api/features");
  const account = await page.evaluate(async (servers) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const one = await core.runRegister(), dek = await c.generateDEK(), home_dek = await c.exportDEK(dek);
    await core.putBlob(one.token, await c.sealBlob({ v: 1, servers }, dek, { [one.credId]: await c.wrapDEK(dek, await c.kekFromPRF(one.prf)) }), "0");
    sessionStorage.setItem("home_token", one.token); sessionStorage.setItem("home_dek", home_dek);
    return [one.token, home_dek];
  }, list);
  const sent = [];
  ctx.on("request", (r) => sent.push({ url: r.url(), method: r.method(), body: r.postData() || "", headers: r.headers() }));
  await ctx.route((u) => u.hostname.endsWith(".test"), (r) => {
    const u = new URL(r.request().url());
    if (u.pathname !== "/api/me") return r.fulfill({ contentType: "text/html", body: "<title>" + u.origin + "</title>" });
    const a = answers[u.searchParams.get("token")];
    if (a === "offline") return r.abort();
    if (a) return r.fulfill({ headers: { "access-control-allow-origin": HOME }, ...a });
  });
  const p = { v: 1, nonce: "n", ret: CHOIR, native: false, auto: true, entry: { url: CHOIR, name: "Fake", credentials: key("new"), ...entry }, ...payload };
  await page.goto(`${HOME}/enroll#${raw ?? Buffer.from(JSON.stringify(p)).toString("base64url")}`);
  const reader = await ctx.newPage();
  await reader.goto(HOME + "/api/features");
  const listed = () => reader.evaluate(async ([token, dek]) => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    return (await c.openBlob((await core.fetchBlob(token)).bytes, await c.importDEK(dek))).obj.servers;
  }, account);
  const abroad = () => sent.filter((r) => new URL(r.url).origin !== HOME);
  return { ctx, page, sent, abroad, listed };
}
const asks = (page, which, entry) => page.getByRole("alertdialog", { name: words(which, entry).title, exact: true }).waitFor();
const buttons = (page) => page.locator("#actions button").allInnerTexts();
const press = (page, name) => page.getByRole("button", { name, exact: true }).click();
const focused = (page) => page.evaluate(() => document.activeElement.textContent);
const saves = (page) => page.waitForURL(CHOIR + "/**");

const cases = {
  "both keys work: keeping is the main answer, and Enter gives it": async () => {
    const { page, listed, abroad } = await visit({ answers: { "t-old": YES, "t-new": YES }, payload: { ret: "https://evil.test" } }), w = words("two");
    await asks(page, "two");
    assert.deepEqual(await buttons(page), [w.keep, w.replace]);
    assert.equal(await page.locator("#entry-name").innerText(), "Choir", "the list's name for it, not the link's");
    assert.equal(await page.getByRole("alertdialog").evaluate((d) => d.getAttribute("aria-describedby").split(" ").map((id) => document.getElementById(id).textContent).join(" ")), w.body + " " + w.loss);
    assert.equal(await focused(page), w.keep);
    await page.keyboard.press("Enter");
    await page.getByRole("heading", { name: words("kept").title }).waitFor();
    assert.equal(await focused(page), words("kept").title);
    assert.equal(await page.locator("#enroll-sub").innerText(), words("kept").body);
    assert.deepEqual(await buttons(page), [words("kept").back]);
    assert.deepEqual(await listed(), [saved()], "nothing has changed");
    // The way back is to the space on the list, whatever the link said.
    await page.keyboard.press("Tab");
    await page.keyboard.press("Enter");
    await page.waitForURL(CHOIR + "/");
    assert(!abroad().some((r) => r.url.includes("evil")));
  },
  "replacing it, when they say so": async () => {
    const { page, listed } = await visit({ answers: { "t-old": YES, "t-new": YES } });
    await asks(page, "two");
    await press(page, words("two").replace);
    await saves(page);
    assert.deepEqual(await listed(), [saved({ name: "Fake", credentials: key("new") })]);
  },
  "the saved key has stopped working: saving this one leads, but it's still asked": async () => {
    const { page, listed } = await visit({ answers: { "t-old": NO, "t-new": YES } }), w = words("dead");
    await asks(page, "dead");
    assert.deepEqual(await buttons(page), [w.replace, w.keep]);
    assert.equal(await page.locator("#actions button").first().getAttribute("class"), "", "the main button");
    assert.equal(await focused(page), w.title);
    await page.keyboard.press("Enter");
    await sleep(300);
    assert.deepEqual(await listed(), [saved()], "not until they choose");
    await page.keyboard.press("Tab");
    assert.equal(await focused(page), w.replace);
    await page.keyboard.press("Enter");
    await saves(page);
    assert.deepEqual((await listed())[0].credentials, key("new"));
  },
  "the saved key has stopped working, and they keep it": async () => {
    const { page, listed } = await visit({ answers: { "t-old": NO, "t-new": YES } });
    await asks(page, "dead");
    await press(page, words("dead").keep);
    await page.getByRole("heading", { name: words("kept").title }).waitFor();
    assert.deepEqual(await listed(), [saved()]);
  },
  "anything but the space's own refusal is the first question": async () => {
    await Promise.all(Object.entries({
      "another refusal": { status: 403, json: { error: "invalid invite" } }, "a page": { status: 403, body: "<html>" },
      "a server error": { status: 500, json: NO.json }, "offline": "offline", "no answer": undefined,
      "a space that answers another home, or none": { ...NO, headers: { "access-control-allow-origin": "https://other-home.test" } }, "sent elsewhere": { status: 302, headers: { "access-control-allow-origin": "*", location: "https://evil.test/api/me" } },
    }).map(async ([what, answer]) => {
      const { page, abroad } = await visit({ answers: { "t-old": answer, "t-new": YES } });
      await asks(page, "two").catch(() => assert.fail(what));
      assert(abroad().every((r) => new URL(r.url).origin === CHOIR), what);
    }));
  },
  "this browser's key has stopped working, or might have: the first question, and the list's token stays here": async () => {
    await Promise.all([NO, "offline", undefined].map(async (answer) => {
      const { page, abroad } = await visit({ answers: { "t-old": NO, "t-new": answer } });
      await asks(page, "two");
      assert.equal(await focused(page), words("two").keep);
      assert.deepEqual(abroad().map((r) => r.url), [CHOIR + "/api/me?token=t-new"]);
    }));
  },
  "the browser asks the space itself, and home hears nothing of it": async () => {
    const { page, sent, abroad } = await visit({ answers: { "t-old": NO, "t-new": YES } });
    await asks(page, "dead");
    assert.deepEqual(abroad().map((r) => r.url), [CHOIR + "/api/me?token=t-new", CHOIR + "/api/me?token=t-old"]);
    for (const r of abroad()) assert(!r.headers.referer && !r.headers.cookie && !r.headers.authorization);
    for (const r of sent) if (!abroad().includes(r)) assert.doesNotMatch(r.url.split("#")[0] + r.body + JSON.stringify(r.headers), /choir|t-old|t-new/i);
  },
  "a link to somewhere else never gets the list's token": async () => {
    await Promise.all(["https://choir.test.evil.test", "https://choir.test@evil.test", "https://evil.test/https://choir.test", "https://choir.test:444", "http://choir.test"].map(async (url) => {
      const { page, abroad, listed } = await visit({ entry: { url }, answers: { "t-old": NO, "t-new": YES } });
      await page.waitForFunction(() => document.getElementById("badge")?.classList.contains("sealed") ?? true);
      assert(!abroad().some((r) => r.url.includes("t-old")), url);
      assert.deepEqual((await listed())[0], saved(), url);
    }));
  },
  "the page can reach home and that one space, and nothing else": async () => {
    const reach = (page, url) => page.evaluate((u) => fetch(u).then((r) => r.status, () => "blocked"), url);
    const { page } = await visit({ answers: { "t-old": YES, "t-new": YES } });
    await asks(page, "two");
    assert.equal(await reach(page, CHOIR + "/api/me?token=t-new"), 200);
    assert.equal(await reach(page, HOME + "/api/features"), 200);
    for (const url of ["https://evil.test/api/me?token=t-new", "https://sub.choir.test/api/me?token=t-new", "https://choir.test:444/api/me?token=t-new"]) {
      const blocked = page.waitForEvent("console", (m) => m.text().includes("Content Security Policy"));
      assert.equal(await reach(page, url), "blocked", url);
      await blocked;
    }
    // Opened with nothing to save, it can reach home alone.
    for (const raw of ["", "nonsense"]) {
      const none = (await visit({ raw, answers: { "t-new": YES } })).page;
      const blocked = none.waitForEvent("console", (m) => m.text().includes("Content Security Policy"));
      assert.equal(await reach(none, CHOIR + "/api/me?token=t-new"), "blocked");
      await blocked;
    }
  },
  "a link can't widen that limit, or add a rule of its own": async () => {
    await Promise.all(["https://*", "https://*.evil.test", "https://a;connect-src", "https://a,b.test"].map(async (url) => {
      const { page, abroad } = await visit({ list: [saved({ url })], entry: { url }, answers: { "t-old": NO, "t-new": YES } });
      await asks(page, "two"); // the first question, as nobody can be asked
      assert.deepEqual(abroad(), [], url);
      assert.equal(await page.locator('meta[http-equiv="Content-Security-Policy"]').getAttribute("content"), "connect-src 'self'");
      for (const to of ["https://evil.test/x", "https://sub.evil.test/x"]) {
        const blocked = page.waitForEvent("console", (m) => m.text().includes("Content Security Policy"));
        assert.equal(await page.evaluate((u) => fetch(u).then((r) => r.status, () => "blocked"), to), "blocked", url);
        await blocked;
      }
    }));
  },
  "the same member with another post-quantum key: nobody's asked, and the words are the old ones": async () => {
    const { page, abroad } = await visit({ list: [saved({ credentials: { ...key("new"), token: "t-old", userPqPriv: "A" } })], answers: { "t-old": NO, "t-new": YES } });
    await asks(page, "same");
    assert.deepEqual(await buttons(page), [words("same").keep, words("same").replace]);
    assert.equal(await focused(page), words("same").keep);
    assert.deepEqual(abroad(), []);
  },
  "opened by hand, from an installed app, and when saving fails": async () => {
    const { page, ctx, listed } = await visit({ answers: { "t-old": YES, "t-new": YES }, payload: { auto: false, native: true } });
    await press(page, "Sign in and save");
    await asks(page, "two");
    let fail = true;
    await ctx.route("**/api/blob", (r) => fail && r.request().method() === "PUT" ? r.abort() : r.continue());
    await press(page, words("two").replace);
    await page.locator("#status.error").waitFor();
    assert.deepEqual(await listed(), [saved()]);
    // The card is as it was, and trying again asks again.
    assert.equal(await page.getByRole("alertdialog").count(), 0);
    assert.equal(await page.locator("#enroll-title").innerText(), words("same").title);
    fail = false;
    await press(page, "Sign in and save");
    await asks(page, "two");
    await press(page, words("two").keep);
    await page.getByText(words("kept").close).waitFor();
    assert.deepEqual(await buttons(page), [], "there's no page to go back to");
  },
  "it fits and can be read, at 320 px, with a long name, light and dark": async () => {
    const long = saved({ name: "TheSaturdayMorningIntergenerationalCommunityChoirOfGreaterDublin" });
    for (const [which, answers] of [["two", { "t-old": YES, "t-new": YES }], ["dead", { "t-old": NO, "t-new": YES }]])
      for (const [list, name] of [[saved(), "choir"], [long, "long"]]) {
        const { page } = await visit({ list: [list], answers });
        await asks(page, which, list);
        for (const step of [which, "kept"]) {
          if (step === "kept") { await press(page, words(which, list).keep); await page.getByRole("heading", { name: words("kept").title }).waitFor(); }
          for (const width of [1280, 390, 320]) for (const colorScheme of ["light", "dark"]) {
            await page.setViewportSize({ width, height: 760 });
            await page.emulateMedia({ colorScheme });
            const at = [which, step, name, width, colorScheme].join(" "), seen = await page.evaluate(measure);
            assert(seen.wide <= width, at + ": wider than the page, " + seen.wide);
            assert(seen.items.length >= 3, at);
            for (const s of seen.items) {
              assert(s.contrast >= 4.5, `${at}: "${s.text}" ${s.contrast}`);
              assert(!s.clipped, `${at}: "${s.text}" is cut off`);
              if (s.height) assert(s.height >= 40, `${at}: "${s.text}" is ${s.height} px high`);
            }
            if (process.env.LCHAT_SHOTS && width !== 1280 + (name === "long")) await page.screenshot({ path: path.join(process.env.LCHAT_SHOTS, `two-keys-${at.replaceAll(" ", "-")}.png`), fullPage: true });
          }
        }
        await page.context().close();
      }
  },
};

// measure, in the page: every text on the card, how it stands out, if it fits.
function measure() {
  const paint = document.createElement("canvas").getContext("2d", { willReadFrequently: true });
  const rgb = (c) => { paint.clearRect(0, 0, 1, 1); paint.fillStyle = c; paint.fillRect(0, 0, 1, 1); return [...paint.getImageData(0, 0, 1, 1).data]; };
  const light = (c) => { const [r, g, b] = c.map((v) => (v /= 255) <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
  const behind = (el) => { for (; el; el = el.parentElement) { const c = rgb(getComputedStyle(el).backgroundColor); if (c[3] === 255) return c; } return [255, 255, 255]; };
  const card = document.querySelector(".card").getBoundingClientRect();
  return { wide: document.documentElement.scrollWidth, items: [...document.querySelectorAll("#entry-name, #enroll-title, #enroll-sub, #actions p, #actions button")].map((el) => {
    const [a, b] = [light(rgb(getComputedStyle(el).color)), light(behind(el))], r = document.createRange();
    r.selectNodeContents(el);
    const text = r.getBoundingClientRect(), box = el.getBoundingClientRect();
    return { text: el.textContent.slice(0, 40), contrast: +((Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05)).toFixed(2),
      clipped: text.left < card.left || text.right > card.right || el.scrollWidth > el.clientWidth + 1, height: el.tagName === "BUTTON" ? box.height : 0 };
  }) };
}

let failed = 0;
try {
  for (let t = 0; t < 50; t++) { try { await fetch(HOME); break; } catch { await sleep(100); } }
  const todo = Object.entries(cases).filter(([name]) => !process.env.ONLY || name.includes(process.env.ONLY));
  // Each case has browsers and an account of its own, so three go at a time.
  await Promise.all([0, 1, 2].map(async () => {
    for (let c; (c = todo.shift());) {
      try { await c[1](); console.log("ok   " + c[0]); }
      catch (err) { failed++; console.log("FAIL " + c[0] + "\n" + err.stack); }
    }
  }));
} finally {
  await browser.close();
  server.stdin.end();
  await gone;
}
process.exit(failed ? 1 : 0);
