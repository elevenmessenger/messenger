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

import { encryptBytes, generateKey, wrapThreadKey } from "../../web/static/crypto.js";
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
    for (let i = 0; i < N_MESSAGES; i++) {
      if (i % (1 + (i % 3)) === 0) author = 1 + ((author + 3) % (members.length - 1));
      const last = i === N_MESSAGES - 1;
      const text = last ? `end of ${name}` : `message ${i} in ${name} — a line of ordinary chat text to wrap`;
      await postMessage(base, th, members[author], text, (t += 60_000));
    }
    threads.push({ name, marker: `end of ${name}` });
  }
  return { cass, threads };
}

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
    const { chromium } = await import(PW || "playwright").catch(() => {
      throw new Error("Playwright not found — `npm i --no-save playwright`, or point $LCHAT_PLAYWRIGHT at its index.mjs");
    });
    const browser = await chromium.launch({ headless: !HEADED });
    const results = [];
    for (const theme of THEMES) {
      const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
      const page = await ctx.newPage();
      // A page error means the timings measured a broken app — fail loudly.
      const errors = [];
      page.on("pageerror", (e) => errors.push(e.message));
      // Context-level so service-worker fetches count too. Boot fetches are
      // counted separately with their distinct ids: every member photo is one
      // blob, so boot requests > distinct ids means duplicated downloads.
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

      const switches = { cold: [], warm: [] };
      const blobBefore = blobReqs;
      let warmBlobs = 0;
      for (let round = 0; round < ROUNDS; round++) {
        const roundBlobs = blobReqs;
        for (const th of threads) {
          const ms = await page.evaluate(async ({ name, marker }) => {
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
          }, th);
          (round === 0 ? switches.cold : switches.warm).push(ms);
          await page.waitForTimeout(250);
        }
        if (round > 0) warmBlobs += blobReqs - roundBlobs;
      }
      // The app's own spans (web/static/perf.js): which path each open took
      // and where its time went — the same entries a real device records.
      const spans = await page.evaluate(() => (window.lchatPerf ? window.lchatPerf.recent() : []));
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
      });
      if (errors.length) throw new Error(`page errors under ${theme}:\n  ${errors.join("\n  ")}`);
      await ctx.close();
    }
    await browser.close();

    const r1 = (x) => (Number.isFinite(x) ? Math.round(x) : "–");
    console.log(`\nperf web — ${N_THREADS} chats × ${N_MESSAGES} messages, ${N_MEMBERS} members with photos, ${ROUNDS} rounds\n`);
    console.log("theme      cold load  boot blobs (distinct)  first-visit p50/p95   warm p50/p95   worst LoAF  switch blobs first/warm");
    for (const r of results) {
      console.log(
        `${r.theme.padEnd(10)} ${String(r1(r.coldMs)).padStart(7)}ms  ` +
          `${String(r.bootReqs).padStart(10)} (${r.bootIds})`.padEnd(23) +
          `${String(r1(pct(r.first, 50))).padStart(8)}/${String(r1(pct(r.first, 95))).padEnd(8)}ms  ` +
          `${String(r1(pct(r.warm, 50))).padStart(5)}/${String(r1(pct(r.warm, 95))).padEnd(6)}ms  ` +
          `${String(r1(r.lofMax)).padStart(7)}ms  ${String(r.blobFirst).padStart(9)}/${r.blobWarm}`,
      );
    }
    console.log("\nthread.open spans (app-recorded), by path — median ms per phase:");
    for (const r of results) {
      const by = {};
      for (const e of r.spans.filter((e) => e.name === "thread.open")) (by[e.detail] = by[e.detail] || []).push(e);
      for (const [p, es] of Object.entries(by)) {
        const phases = {};
        for (const e of es) for (const [l, ms] of e.phases) (phases[l] = phases[l] || []).push(ms);
        const parts = Object.entries(phases).map(([l, xs]) => `${l} ${pct(xs, 50)}`).join(" · ");
        console.log(`  ${r.theme.padEnd(8)} ${p.padEnd(8)} n=${String(es.length).padEnd(3)} total ${pct(es.map((e) => e.ms), 50)}  (${parts})`);
      }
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
