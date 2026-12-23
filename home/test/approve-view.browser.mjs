// 🤖 approve-view.browser.mjs: the approval screen in a real browser. What a
// Return or Space does depends on where focus is, which Node can't see, so
// this isn't part of `npm test`. Run it when the approval screen changes:
//
//   go build -o /tmp/eleven-home ./home
//   LCHAT_PLAYWRIGHT=<path to playwright/index.mjs> \
//     node home/test/approve-view.browser.mjs /tmp/eleven-home
//
// It starts that home server on a spare port with a throwaway database. Each
// case makes its own account with a virtual passkey, opens the list of spaces
// in the page, and plays the new device from here over the real relay with the
// real crypto (approvals.js). LCHAT_CHROMIUM names a browser to use when
// Playwright's own isn't installed.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { commitFor, formatSAS, newApprovalKeys, openHandover, sasFor, sealLabel } from "../web/static/approvals.js";
import { exportDEK } from "../web/static/crypto.js";

const bin = process.argv[2];
if (!bin) { console.error("usage: node home/test/approve-view.browser.mjs <home binary>"); process.exit(2); }
const { chromium } = await import(process.env.LCHAT_PLAYWRIGHT || "playwright").catch(() => {
  throw new Error("Playwright not found: point LCHAT_PLAYWRIGHT at its index.mjs");
});

const port = await new Promise((done) => {
  const s = createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => done(p)); });
});
const HOME = `http://localhost:${port}`;
const dir = mkdtempSync(path.join(tmpdir(), "eleven-approve-"));
const server = spawn(bin, ["-addr", `127.0.0.1:${port}`, "-db", path.join(dir, "home.db"), "-origin", HOME], { stdio: "ignore" });
const browser = await chromium.launch({ executablePath: process.env.LCHAT_CHROMIUM || undefined });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---- the two devices ------------------------------------------------------------

// openList: a fresh account with its list of spaces unlocked on the page, and
// a second session of the same account for the new device.
async function openList() {
  const ctx = await browser.newContext();
  const page = await ctx.newPage();
  const cdp = await ctx.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: {
    protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true,
    hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true,
  } });
  await page.goto(HOME);
  const made = await page.evaluate(async () => {
    const core = await import("/static/backup-core.js"), c = await import("/static/crypto.js");
    const one = await core.runRegister();
    const two = await core.runLogin();
    const dek = await c.generateDEK();
    const keys = { [one.credId]: await c.wrapDEK(dek, await c.kekFromPRF(one.prf)) };
    await core.putBlob(one.token, await c.sealBlob({ v: 1, servers: [] }, dek, keys), "0");
    const b64 = await c.exportDEK(dek);
    sessionStorage.setItem("home_token", one.token);
    sessionStorage.setItem("home_cred", one.credId);
    sessionStorage.setItem("home_dek", b64);
    return { token: two.token, dek: b64 };
  });
  return { ctx, page, ...made };
}

function newDevice(token) {
  const call = async (p, method = "GET", body) => {
    const r = await fetch(HOME + "/api/approvals" + p, { method,
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" }, body: body && JSON.stringify(body) });
    return { status: r.status, body: r.ok ? await r.json().catch(() => ({})) : {} };
  };
  let keys, id;
  return {
    async ask() {
      keys = await newApprovalKeys();
      const r = await call("", "POST", { commit: await commitFor(keys.pub, keys.nonce) });
      assert.ok(r.body.id, "the request opened: HTTP " + r.status);
      id = r.body.id;
    },
    // reveal: answers the page's half; returns the code this device shows.
    async reveal() {
      for (let i = 0; i < 100; i++) {
        const v = (await call("/" + id)).body;
        if (v.pub_a) {
          await call("/" + id + "/reveal", "POST", { pub: keys.pub, nonce: keys.nonce, label: await sealLabel("Safari on iPhone", v.pub_a) });
          this.pubA = v.pub_a;
          return formatSAS(await sasFor(keys.pub, keys.nonce, v.pub_a, v.nonce_a));
        }
        await sleep(50);
      }
      throw new Error("the page never answered the request");
    },
    state: async () => (await call("/" + id)).body.state,
    async key() {
      const r = await call("/" + id + "/claim", "POST");
      return exportDEK(await openHandover(r.body.wrap, keys.priv, this.pubA));
    },
  };
}

// atTheCode: the page at the moment its code lands. `during` runs from before
// the code is there until after it has appeared (someone still typing).
async function atTheCode(during) {
  const a = await openList();
  const dev = newDevice(a.token);
  await dev.ask();
  await a.page.reload();
  await a.page.waitForSelector("#approve-view:not(.hidden)");
  const typing = during && during(a.page);
  const code = await dev.reveal();
  await a.page.waitForSelector("#approve-view-code:not(.hidden)", { polling: "raf" });
  return { ...a, dev, code, typing };
}
const focused = (page) => page.evaluate(() => document.activeElement.id);
const title = (page) => page.textContent("#approve-view-title");
const nothingShared = async (t) => {
  assert.equal(await t.dev.state(), "revealed", "nothing was approved");
  assert.match(await title(t.page), /open your spaces\?$/);
};
const approved = async (t) => {
  await t.page.waitForFunction(() => document.querySelector("#approve-view-title").textContent === "Done");
  assert.equal(await t.dev.key(), t.dek, "the new device holds the key to the saved spaces");
};
const blocked = async (t) => {
  await t.page.waitForFunction(() => document.querySelector("#approve-view-title").textContent === "Blocked");
  assert.equal(await t.dev.state(), "declined", "the new device hears no");
};

// ---- the cases --------------------------------------------------------------------

const cases = {
  "the code gets focus, and is read with its question": async () => {
    const t = await atTheCode();
    assert.equal(await focused(t.page), "approve-view-code");
    assert.equal(await t.page.textContent("#approve-view-code"), t.code, "both screens show the same code");
    const read = await t.page.getAttribute("#approve-view-code", "aria-label");
    assert.equal(read, "Code " + t.code.replace(" ", "").split("").join(" "));
    assert.match(await t.page.getAttribute("#approve-view-code", "aria-describedby"), /approve-view-title/);
    return t;
  },
};
for (const key of ["Enter", "Space"]) {
  cases[`${key} as the code lands approves nothing, then or later`] = async () => {
    const t = await atTheCode();
    await t.page.keyboard.press(key);
    await nothingShared(t);
    await sleep(1000); // past the wait: focus alone has to hold
    await t.page.keyboard.press(key);
    await sleep(300);
    await nothingShared(t);
    return t;
  };
  cases[`${key} pressed over and over while the code lands approves nothing`] = async () => {
    const t = await atTheCode(async (page) => { for (let i = 0; i < 50; i++) { await page.keyboard.press(key); await sleep(80); } });
    await t.typing;
    await nothingShared(t);
    return t;
  };
  cases[`Tab then ${key} approves`] = async () => {
    const t = await atTheCode();
    await t.page.keyboard.press("Tab");
    assert.equal(await focused(t.page), "approve-view-go");
    await sleep(900);
    await t.page.keyboard.press(key);
    await approved(t);
    return t;
  };
  cases[`Tab, Tab then ${key} says not me`] = async () => {
    const t = await atTheCode();
    await t.page.keyboard.press("Tab");
    await t.page.keyboard.press("Tab");
    assert.equal(await focused(t.page), "approve-view-no");
    await t.page.keyboard.press(key);
    await blocked(t);
    return t;
  };
}
// tooSoon: act on Allow the moment its code lands, and nothing is shared. Timed
// inside the page: on a busy machine the press can arrive after the wait, where
// it rightly approves, so that go proves nothing and is run again.
async function tooSoon(act) {
  const clock = (page) => page.evaluate(() => {
    const code = document.querySelector("#approve-view-code");
    new MutationObserver(() => { if (!code.classList.contains("hidden")) window.shown ??= performance.now(); })
      .observe(code, { attributes: true });
    addEventListener("click", (e) => { window.pressed ??= { on: e.target.id, at: performance.now() }; }, true);
  });
  for (let go = 0; go < 6; go++) {
    const t = await atTheCode(clock);
    await act(t.page);
    await sleep(300);
    const { on, waited } = await t.page.evaluate(() => ({ on: window.pressed?.on, waited: window.pressed?.at - window.shown }));
    assert.equal(on, "approve-view-go", "the press landed on Allow");
    if (waited > 750) { await t.ctx.close(); continue; }
    await nothingShared(t);
    return t;
  }
  throw new Error("this machine is too busy to press Allow within 0.8 seconds");
}
cases["Tab then Enter straight away waits for the 0.8 seconds"] = () => tooSoon(async (page) => {
  await page.keyboard.press("Tab");
  await page.keyboard.press("Enter");
});
cases["a click as the code lands approves nothing; a later one approves"] = async () => {
  const t = await tooSoon(async (page) => {
    // A raw click: page.click first waits for the button to settle.
    const box = await page.evaluate(() => {
      const r = document.querySelector("#approve-view-go").getBoundingClientRect();
      return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    });
    await page.mouse.click(box.x, box.y);
  });
  await sleep(700);
  await t.page.click("#approve-view-go");
  await approved(t);
  return t;
};
cases["Not me by mouse, at once"] = async () => {
  const t = await atTheCode();
  await t.page.click("#approve-view-no");
  await blocked(t);
  await t.page.click("#approve-view-no"); // now "Close"
  await t.page.waitForSelector("#vault:not(.hidden)");
  return t;
};

cases["the device asks again with its code up: the new code is one press away"] = async () => {
  const t = await atTheCode();
  const again = newDevice(t.token);
  await again.ask(); // a reload over there: home drops the first request
  await t.page.waitForFunction(() => document.querySelector("#approve-view-go").textContent === "Show the new code");
  await t.page.waitForSelector("#approve-view-go:not(.hidden)");
  assert.equal(await title(t.page), "That request is no longer open.", "the screen doesn't move on by itself");
  assert.equal(await t.page.textContent("#approve-view-note"), "The device asked again.");
  await t.page.click("#approve-view-go");
  const code = await again.reveal();
  await t.page.waitForSelector("#approve-view-code:not(.hidden)");
  assert.equal(await t.page.textContent("#approve-view-code"), code);
  await sleep(900);
  await t.page.click("#approve-view-go");
  await approved({ ...t, dev: again });
  return t;
};

// ---- run them, three at a time -----------------------------------------------------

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
      try { await (await run()).ctx.close(); console.log("PASS  " + name); }
      catch (e) { failures++; console.log("FAIL  " + name + "  —  " + e.message.split("\n")[0]); }
    }
  }));
} finally {
  await browser.close();
  server.kill();
  rmSync(dir, { recursive: true, force: true });
}
console.log(failures ? `\n${failures} FAILED` : "\nALL PASSED");
process.exit(failures ? 1 : 0);
