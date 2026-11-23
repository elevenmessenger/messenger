#!/usr/bin/env node
// 🤖 web-switch — `./tools/dev perf web`: how long does switching chats take
// in the web app, per theme? (docs/performance.md § The web app)
//
// Self-contained and hermetic: builds nothing (pass a binary, or it uses
// ./lchat — `go build -o lchat .` first), starts a throwaway server on a free
// port with a temp DB, seeds a heavy-ish space THROUGH THE REAL PROTOCOL
// (members with encrypted profile photos, several long group chats), signs a
// headless Chromium in, then for each theme switches between the chats and
// times each switch from the click to the frame after the new chat's newest
// message is in the DOM.
//
// It reads the app's own perf spans too (web/static/perf.js — the same
// `thread.open` span a slow switch on a real device records), so the bench and
// the field ledger measure the same thing.
//
// Readings per theme: median / p95 switch ms, the worst long-animation-frame
// during switching, and how many /api/blob requests the switches made (a
// warm switch should make ~none: every photo is already decrypted).
//
// Usage:
//   node tools/perf/web-switch.mjs [--bin ./lchat] [--themes classic,gather]
//        [--threads 6] [--messages 300] [--members 12] [--rounds 3] [--headed]
//        [--latency ms]   (add round-trip latency per request, like a real network)
// Playwright: resolved from $LCHAT_PLAYWRIGHT, else `import("playwright")`.
//
// Wall time on one machine only compares with itself (like `perf mac`); the
// request counts compare anywhere.

import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { webcrypto } from "node:crypto";
if (!globalThis.crypto) globalThis.crypto = webcrypto;

import { encrypt, encryptBytes, generateKey, wrapThreadKey } from "../../web/static/crypto.js";
import {
  provisionMember,
  createThread,
  postMessage,
  postJSON,
  mintDeviceLink,
} from "../marketing-shots/demo-lib.mjs";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const args = process.argv.slice(2);
const opt = (name, def) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : def;
};
if (args.includes("-h") || args.includes("--help")) {
  console.log(readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1, 28).join("\n"));
  process.exit(0);
}
const BIN = path.resolve(opt("bin", path.join(ROOT, "lchat")));
const THEMES = opt("themes", "classic,gather").split(",");
const N_THREADS = +opt("threads", 6);
const N_MESSAGES = +opt("messages", 300);
const N_MEMBERS = +opt("members", 12);
const ROUNDS = +opt("rounds", 3);
const HEADED = args.includes("--headed");
const LATENCY = +opt("latency", 0); // extra ms per request (CDP), to stand in for a real network
const BROWSER = opt("browser", "chromium"); // or webkit — Safari's engine scrolls differently
const HOP_SETTLE = +opt("settle", 250); // ms watched after each switch
const STRICT_HOP = args.includes("--strict-hop"); // exit 1 if any switch moved
const ADMIN = "perf-bench-admin";

const freePort = () =>
  new Promise((res, rej) => {
    const s = createServer();
    s.listen(0, "127.0.0.1", () => {
      const { port } = s.address();
      s.close(() => res(port));
    });
    s.on("error", rej);
  });

async function startServer() {
  const dir = mkdtempSync(path.join(os.tmpdir(), "lchat-perf-"));
  const port = await freePort();
  const proc = spawn(BIN, [], {
    env: {
      ...process.env,
      LCHAT_DB: path.join(dir, "perf.db"),
      LCHAT_ADMIN_TOKEN: ADMIN,
      LCHAT_GROUP_NAME: "Perf bench",
      LCHAT_SKIP_SETUP: "1",
      ADDR: `127.0.0.1:${port}`,
    },
    stdio: ["ignore", "ignore", "pipe"],
  });
  let log = "";
  proc.stderr.on("data", (d) => (log += d));
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 100; i++) {
    try {
      if ((await fetch(`${base}/api/version`)).ok) return { base, proc, dir };
    } catch {}
    await new Promise((r) => setTimeout(r, 100));
  }
  proc.kill();
  throw new Error(`server did not start:\n${log.slice(-2000)}`);
}

// Members with photos (one shared instance key, granted to all), N group chats
// of everyone, messages in runs of 1–3 by one author so the feed has a real
// mix of sender headers and continuations.
async function seed(base) {
  const names = ["Cass", "Aoife", "Marcus", "Devi", "Niamh", "Tomás", "Priya", "Oisín", "Lena", "Kofi", "Mei", "Sam", "Ruth", "Ivo", "Zara", "Finn"];
  const members = [];
  for (let i = 0; i < N_MEMBERS; i++) {
    const name = names[i % names.length] + (i >= names.length ? ` ${i}` : "");
    // All admins: admins skip the per-user message brake, which a seed of
    // hundreds of messages a second would otherwise trip.
    members.push(await provisionMember(base, ADMIN, name, { grantsAdmin: true }));
  }
  const cass = members[0];
  const ik = await generateKey();
  const grants = [];
  for (const m of members) grants.push({ user_id: m.userId, wrapped: await wrapThreadKey(ik.b64, m.publicKey) });
  await postJSON(`${base}/api/instance-key`, { token: cass.token, grants });
  const photo = readFileSync(path.join(ROOT, "web/static/icon-192.png"));
  for (const m of members) {
    const enc = await encryptBytes(ik.key, new Uint8Array(photo));
    const up = await fetch(`${base}/api/upload?token=${encodeURIComponent(m.token)}`, { method: "POST", body: enc });
    const { id } = await up.json();
    await postJSON(`${base}/api/avatar`, { token: m.token, blob_id: id, alt_blob: "" });
  }
  const threads = [];
  const start = Date.now() - N_THREADS * N_MESSAGES * 60_000;
  let t = start;
  for (let ti = 0; ti < N_THREADS; ti++) {
    const name = `Chat ${ti + 1}`;
    const th = await createThread(base, name, cass, members);
    let author = 1;
    let firstId = 0;
    for (let i = 0; i < N_MESSAGES; i++) {
      if (i % (1 + (i % 3)) === 0) author = 1 + ((author + 3) % (members.length - 1));
      const last = i === N_MESSAGES - 1;
      // A link every so often, and one near the end: its preview card lands
      // AFTER the chat paints and grows the row (the bench answers /api/unfurl
      // itself, late) — the growth a first open has to absorb without moving.
      const link = i % 25 === 7 || i === N_MESSAGES - 3 ? ` https://example.test/${ti}/${i}` : "";
      const text = last ? `end of ${name}` : `message ${i} in ${name} — a line of ordinary chat text to wrap${link}`;
      const row = await postMessage(base, th, members[author], text, (t += 60_000));
      if (!firstId) firstId = row.id;
    }
    threads.push({ name, marker: `end of ${name}`, th, firstId });
  }
  return { cass, threads };
}

// Give a chat the shape most real group chats have: it used an app once (a
// poll, a to-do), long ago, so its encrypted app snapshot's horizon sits at
// its first message and everything since is plain chat. Opening it walks
// that backlog (shell.js seedAppState) — the multi-second switches on team,
// 2026-10-26. Re-run before each theme so every theme starts from the same
// stale horizon (the app moves it forward as it reads).
async function staleSnapshot(base, token, { th, firstId }) {
  const url = `${base}/api/threads/${encodeURIComponent(th.threadId)}/state`;
  const cur = await (await fetch(`${url}?token=${encodeURIComponent(token)}&slot=apps`)).json();
  const blob = await encrypt(th.key, { states: {}, upTo: firstId });
  const r = await fetch(url, {
    method: "PUT",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token, slot: "apps", blob, version: cur.version || 0 }),
  });
  if (!r.ok) throw new Error(`snapshot PUT ${r.status}`);
}

// Click a chat in the sidebar; resolve with ms from the click to the frame
// after its newest message is in the feed.
function switchTo(page, { name, marker }) {
  return page.evaluate(async ({ name, marker }) => {
    const row = [...document.querySelectorAll("#thread-list .thread-row")].find((r) => r.textContent.includes(name));
    if (!row) throw new Error(`no row ${name}`);
    const t0 = performance.now();
    row.click();
    const frame = () => new Promise((r) => requestAnimationFrame(r));
    for (let i = 0; i < 2000; i++) {
      await frame();
      const feed = document.querySelector("#app-pane .chatapp-feed");
      if (feed && feed.isConnected && feed.textContent.includes(marker)) break;
    }
    await frame(); // the frame that shows it
    return performance.now() - t0;
  }, { name, marker });
}

// The hop watcher: what did the feed LOOK like on every painted frame? A
// MessageChannel task posted from requestAnimationFrame runs right after that
// frame paints, so reading there sees the painted layout — a sample taken
// inside the rAF itself would catch states a ResizeObserver corrects before
// paint, and report hops nobody saw.
const installHopWatch = (page) =>
  page.evaluate(() => {
    window.__hop = [];
    const ch = new MessageChannel();
    ch.port1.onmessage = () => {
      const root = document.querySelector("#app-pane > .chatapp-root");
      const feed = root && root.querySelector(".chatapp-feed");
      if (!feed || !feed.childElementCount) return;
      window.__hop.push({
        t: performance.now(),
        thread: root.dataset.thread,
        top: feed.scrollTop,
        // Where the newest row sits in the viewport. The offset alone can't
        // say: content growing ABOVE moves the offset without moving a pixel.
        pos: feed.lastElementChild.getBoundingClientRect().bottom - feed.getBoundingClientRect().bottom,
        gap: feed.scrollHeight - feed.scrollTop - feed.clientHeight,
        hidden: getComputedStyle(feed).visibility === "hidden" || +getComputedStyle(feed).opacity === 0,
      });
    };
    const tick = () => {
      ch.port2.postMessage(0);
      requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  });

// Painted frames since the last call, reduced to what a member would have
// seen of the chat now open: how far from the bottom it ever sat, and how far
// its newest row travelled on screen between frames.
const readHop = (page) =>
  page.evaluate(() => {
    const all = window.__hop.splice(0);
    if (!all.length) return { frames: 0, maxGap: 0, travel: 0 };
    const cur = all[all.length - 1].thread;
    const xs = all.filter((f) => f.thread === cur && !f.hidden);
    let travel = 0;
    for (let i = 1; i < xs.length; i++) travel += Math.abs(xs[i].pos - xs[i - 1].pos);
    return {
      frames: xs.length,
      maxGap: Math.max(0, ...xs.map((f) => f.gap)),
      offFrames: xs.filter((f) => f.gap > 1).length,
      travel,
      trace: xs.filter((f, i) => i === 0 || f.top !== xs[i - 1].top || f.gap !== xs[i - 1].gap).map((f) => `${Math.round(f.top)}/${Math.round(f.gap)}`).slice(0, 12).join(" "),
    };
  });

const pct = (xs, p) => {
  const s = [...xs].sort((a, b) => a - b);
  return s.length ? s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))] : NaN;
};

async function main() {
  const { base, proc, dir } = await startServer();
  try {
    console.error(`perf web: seeding ${N_MEMBERS} members, ${N_THREADS}×${N_MESSAGES} messages on ${base}…`);
    const { cass, threads } = await seed(base);
    const PW = process.env.LCHAT_PLAYWRIGHT;
    const { chromium, webkit } = await import(PW || "playwright").catch(() => {
      throw new Error("Playwright not found — `npm i --no-save playwright`, or point $LCHAT_PLAYWRIGHT at its index.mjs");
    });
    const browser = await { chromium, webkit }[BROWSER].launch({ headless: !HEADED });
    const results = [];
    for (const theme of THEMES) {
      for (const t of threads) await staleSnapshot(base, cass.token, t);
      const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
      const page = await ctx.newPage();
      if (LATENCY) {
        const cdp = await ctx.newCDPSession(page);
        await cdp.send("Network.enable");
        await cdp.send("Network.emulateNetworkConditions", { offline: false, latency: LATENCY, downloadThroughput: -1, uploadThroughput: -1 });
      }
      // A page error means the timings measured a broken app — fail loudly.
      const errors = [];
      page.on("pageerror", (e) => errors.push(e.message));
      // Context-level so service-worker fetches count too. Boot fetches are
      // counted separately with their distinct ids: every member photo is one
      // blob, so boot requests > distinct ids means duplicated downloads.
      // Link previews: answered here, 150ms late, with a card that has an
      // image — so every link row grows twice after its chat is on screen.
      await ctx.route("**/api/unfurl*", async (route) => {
        await new Promise((r) => setTimeout(r, 150));
        await route.fulfill({ json: { ok: true, title: "A linked page", description: "What the link is about, in a sentence.", image: `${base}/icon-512.png` } });
      });
      let blobReqs = 0;
      const bootIds = new Set();
      let bootReqs = 0;
      let booting = false;
      ctx.on("request", (r) => {
        const p = new URL(r.url()).pathname;
        if (!p.startsWith("/api/blob/")) return;
        blobReqs++;
        if (booting) {
          bootReqs++;
          bootIds.add(p);
        }
      });
      await page.goto(await mintDeviceLink(base, ADMIN, cass, base, "You"), { waitUntil: "networkidle" });
      await page.getByText("Sign in here in the browser").click();
      await page.waitForSelector("#thread-list .thread-row", { timeout: 30000 });
      await page.evaluate((theme) => {
        localStorage.setItem("lchat_theme", theme);
        localStorage.setItem("lchat_perf", "1"); // keep every span, not just the slow ones
      }, theme);

      // Cold load: reload → the restored chat's newest message painted.
      const t0 = Date.now();
      booting = true;
      await page.reload({ waitUntil: "domcontentloaded" });
      await page.waitForSelector(".chatapp-feed", { timeout: 30000 });
      const coldMs = Date.now() - t0;
      await page.waitForTimeout(1500); // let boot settle (instance key, roster)
      booting = false;

      await page.evaluate(() => {
        window.__lofMax = 0;
        try {
          new PerformanceObserver((l) => {
            for (const e of l.getEntries()) window.__lofMax = Math.max(window.__lofMax, e.duration);
          }).observe({ type: "long-animation-frame", buffered: false });
        } catch {}
      });

      await installHopWatch(page);
      const hops = { first: [], warm: [] };
      const switches = { cold: [], warm: [] };
      const blobBefore = blobReqs;
      let warmBlobs = 0;
      for (let round = 0; round < ROUNDS; round++) {
        const roundBlobs = blobReqs;
        for (const th of threads) {
          await readHop(page); // drop the frames of the chat we're leaving
          const ms = await switchTo(page, th);
          (round === 0 ? switches.cold : switches.warm).push(ms);
          await page.waitForTimeout(HOP_SETTLE);
          hops[round === 0 ? "first" : "warm"].push({ chat: th.name, ...(await readHop(page)) });
        }
        if (round > 0) warmBlobs += blobReqs - roundBlobs;
      }
      // The app's own spans (web/static/perf.js): which path each open took
      // and where its time went — the same entries a real device records.
      const spans = await page.evaluate(() => (window.lchatPerf ? window.lchatPerf.recent() : []));
      // A second session: wait out the snapshot-save debounce (apps.js, 3s),
      // reload, and visit every chat once more. The parked panes are gone, so
      // these are first visits again — what a member feels each time they come
      // back. They should be cheaper than the first session's: the app moved
      // each chat's snapshot horizon past the backlog it already read.
      await page.waitForTimeout(4000);
      await page.reload({ waitUntil: "domcontentloaded" });
      await page.waitForSelector(".chatapp-feed", { timeout: 30000 });
      await page.waitForTimeout(1500);
      const again = [];
      await installHopWatch(page);
      hops.next = [];
      for (const th of threads) {
        await readHop(page);
        again.push(await switchTo(page, th));
        await page.waitForTimeout(HOP_SETTLE);
        hops.next.push({ chat: th.name, ...(await readHop(page)) });
      }
      // Messages that land while a chat is parked: coming back to it must show
      // them already in place, not glide down to them.
      const late = async (tag) => {
        for (const t of threads) {
          for (let i = 0; i < 3; i++) await postMessage(base, t.th, cass, `${tag} ${i} in ${t.name}`, Date.now());
          t.marker = `${tag} 2 in ${t.name}`;
        }
      };
      await late("arrived");
      await page.waitForTimeout(500);
      hops.arrived = [];
      for (const th of [...threads].reverse()) {
        await readHop(page);
        await switchTo(page, th);
        await page.waitForTimeout(HOP_SETTLE);
        hops.arrived.push({ chat: th.name, ...(await readHop(page)) });
      }
      // …and while the app was closed: the local store paints the old rows
      // first, then the network brings the new ones.
      await page.goto("about:blank");
      await late("missed");
      await page.goto(base, { waitUntil: "domcontentloaded" });
      await page.waitForSelector(".chatapp-feed", { timeout: 30000 });
      await page.waitForTimeout(1500);
      await installHopWatch(page);
      hops.missed = [];
      for (const th of threads) {
        await readHop(page);
        await switchTo(page, th);
        await page.waitForTimeout(HOP_SETTLE);
        hops.missed.push({ chat: th.name, ...(await readHop(page)) });
      }
      const spansAgain = await page.evaluate(() => (window.lchatPerf ? window.lchatPerf.recent() : []));
      results.push({
        theme,
        coldMs,
        bootReqs,
        bootIds: bootIds.size,
        first: switches.cold,
        warm: switches.warm,
        lofMax: await page.evaluate(() => window.__lofMax),
        blobFirst: blobReqs - blobBefore - warmBlobs,
        blobWarm: warmBlobs,
        spans,
        hops,
        again,
        spansAgain,
      });
      if (errors.length) throw new Error(`page errors under ${theme}:\n  ${errors.join("\n  ")}`);
      await ctx.close();
    }
    await browser.close();

    const r1 = (x) => (Number.isFinite(x) ? Math.round(x) : "–");
    console.log(`\nperf web — ${N_THREADS} chats × ${N_MESSAGES} messages, ${N_MEMBERS} members with photos, ${ROUNDS} rounds\n`);
    console.log("theme      cold load  boot blobs (distinct)  first-visit p50/p95   warm p50/p95   worst LoAF  switch blobs first/warm  next session p50/p95");
    for (const r of results) {
      console.log(
        `${r.theme.padEnd(10)} ${String(r1(r.coldMs)).padStart(7)}ms  ` +
          `${String(r.bootReqs).padStart(10)} (${r.bootIds})`.padEnd(23) +
          `${String(r1(pct(r.first, 50))).padStart(8)}/${String(r1(pct(r.first, 95))).padEnd(8)}ms  ` +
          `${String(r1(pct(r.warm, 50))).padStart(5)}/${String(r1(pct(r.warm, 95))).padEnd(6)}ms  ` +
          `${String(r1(r.lofMax)).padStart(7)}ms  ${String(r.blobFirst).padStart(9)}/${String(r.blobWarm).padEnd(14)}` +
          `${String(r1(pct(r.again, 50))).padStart(6)}/${r1(pct(r.again, 95))}ms`,
      );
    }
    // The hop table: a switch should paint the chat where it will stay. Any
    // frame off the bottom, or any offset travel, is motion a member sees.
    console.log("\nhop — painted frames after each switch (want: 0 off-bottom frames, 0px travel):");
    let hopped = 0;
    for (const r of results) {
      for (const kind of ["first", "warm", "next", "arrived", "missed"]) {
        const hs = r.hops[kind];
        const bad = hs.filter((h) => h.offFrames || h.travel > 1);
        hopped += bad.length;
        console.log(
          `  ${r.theme.padEnd(8)} ${kind.padEnd(8)} ${bad.length}/${hs.length} switches moved · worst gap ${r1(Math.max(0, ...hs.map((h) => h.maxGap)))}px · worst travel ${r1(Math.max(0, ...hs.map((h) => h.travel)))}px`,
        );
        for (const h of bad.slice(0, 4)) console.log(`      ${h.chat}: ${h.offFrames} frames off bottom, travel ${r1(h.travel)}px — top/gap ${h.trace}`);
      }
    }
    if (STRICT_HOP && hopped) process.exitCode = 1;
    console.log("\nthread.open spans (app-recorded), by path — median ms per phase:");
    const byPath = (label, spans) => {
      const by = {};
      for (const e of spans.filter((e) => e.name === "thread.open")) (by[e.detail] = by[e.detail] || []).push(e);
      for (const [p, es] of Object.entries(by)) {
        const phases = {};
        for (const e of es) for (const [l, ms] of e.phases) (phases[l] = phases[l] || []).push(ms);
        const parts = Object.entries(phases).map(([l, xs]) => `${l} ${pct(xs, 50)}`).join(" · ");
        console.log(`  ${label.padEnd(16)} ${p.padEnd(8)} n=${String(es.length).padEnd(3)} total ${pct(es.map((e) => e.ms), 50)}  (${parts})`);
      }
    };
    for (const r of results) {
      byPath(r.theme, r.spans);
      byPath(`${r.theme} next`, r.spansAgain);
      const boot = r.spans.find((e) => e.name === "boot.firstChat");
      const longs = r.spans.filter((e) => e.name === "main.longframe" || e.name === "main.hang");
      if (boot) console.log(`  ${r.theme.padEnd(8)} boot.firstChat ${boot.ms}ms (${boot.detail})`);
      for (const e of longs.slice(-3)) console.log(`  ${r.theme.padEnd(8)} ${e.name} ${e.ms}ms ${e.detail}`);
    }
  } finally {
    proc.kill();
    rmSync(dir, { recursive: true, force: true });
  }
}

main().catch((e) => {
  console.error("perf web:", e.message);
  process.exit(1);
});
