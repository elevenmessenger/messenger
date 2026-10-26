#!/usr/bin/env node
// 🤖 sample-analyze — `./tools/dev perf sample`: profile the RUNNING Mac app
// with macOS's own /usr/bin/sample and digest the call tree into the few
// readings that have found real problems (docs/performance.md):
//
//   - how busy the main thread was (anything near 100% while you click
//     around is a beachball in the making);
//   - the app's own heaviest frames, inclusive (what our code costs, callees
//     and all);
//   - the heaviest SwiftUI / AttributeGraph frames (which phase — layout,
//     preferences, display list — the time goes to);
//   - which PreferenceKey reduce()s run under SwiftUI's preference combiners
//     (DynamicPreferenceCombiner for ForEach, PairPreferenceCombiner for
//     stacks, …), and how much. A key showing here with a big share is a preference being
//     combined across many views — a read or a drop region placed above a
//     long list. That listing is what found #1572's two window-wide walks
//     (RailTooltipKey, DropDestinationCustomConfigurationPref).
//
// Usage:
//   ./tools/dev perf sample [seconds] [--pid N] [--top N] [--keep]
//   ./tools/dev perf sample --file saved-sample.txt     (re-read a saved one)
//
// With no --pid it finds the running Eleven app (any "Eleven…" .app — the
// release app, a dev alt, the demo build); with several running it lists them
// and asks for --pid. Do the slow thing (switch chats, scroll, type) WHILE it
// samples. Sampling itself slows the app for those seconds, so it reads
// heavier than it feels; compare samples with each other, not with a
// stopwatch. A notarized Release build may refuse to be sampled (hardened
// runtime); a Debug build (`./tools/dev run mac`, `./tools/dev alt`) always
// can.

import { execFileSync, spawnSync } from "node:child_process";
import { readFileSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";

function usage(code) {
  console.log(`Usage:
  ./tools/dev perf sample [seconds] [--pid N] [--top N] [--keep]
  ./tools/dev perf sample --file saved-sample.txt

Samples the running Eleven app (default 5s) with /usr/bin/sample and prints the
main thread's busy %, the heaviest app and SwiftUI frames, and which
PreferenceKey reduce()s run under SwiftUI's preference combiners. Use the app (switch
chats, scroll, type) while it samples. Sampling slows the app while it runs, so
compare samples with each other. --keep keeps the raw sample file. A notarized
Release build may refuse to be sampled; a Debug build always can.
Guide: docs/performance.md`);
  process.exit(code);
}

// ---- arguments ---------------------------------------------------------------

const args = process.argv.slice(2);
if (args.includes("-h") || args.includes("--help")) usage(0);
const opt = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const seconds = Number(args.find((a, i) => /^\d+$/.test(a) && !["--pid", "--top"].includes(args[i - 1])) ?? 5);
const top = Number(opt("--top") ?? 15);
let file = opt("--file");

// ---- find + sample the app ---------------------------------------------------

function elevenProcesses() {
  const out = spawnSync("ps", ["-axo", "pid=,comm="], { encoding: "utf8" }).stdout || "";
  return out.split("\n").map((l) => l.trim().match(/^(\d+)\s+(.*)$/)).filter(Boolean)
    .map(([, pid, comm]) => ({ pid: Number(pid), comm }))
    .filter((p) => /\/Eleven[^/]*\.app\/Contents\/MacOS\//.test(p.comm));
}

if (!file) {
  let pid = opt("--pid") ? Number(opt("--pid")) : undefined;
  if (!pid) {
    const found = elevenProcesses();
    if (found.length !== 1) {
      console.error(found.length ? "Several Eleven apps are running — pick one with --pid:" : "No running Eleven app found (start one, or pass --pid).");
      for (const p of found) console.error(`  ${p.pid}  ${p.comm}`);
      process.exit(1);
    }
    pid = found[0].pid;
    console.log(`Sampling ${found[0].comm} (pid ${pid}) for ${seconds}s — use the app now…`);
  }
  file = path.join(os.tmpdir(), `eleven-sample-${pid}-${Date.now()}.txt`);
  const r = spawnSync("/usr/bin/sample", [String(pid), String(seconds), "1", "-mayDie", "-file", file],
                      { stdio: ["ignore", "ignore", "inherit"] });
  if (r.status !== 0) {
    console.error("sample failed (a hardened Release build refuses; try a Debug build).");
    process.exit(1);
  }
}

// ---- parse the call graph ------------------------------------------------------
// `sample` prints one tree per thread. A frame line is: tree glyphs (+ ! : |
// and spaces — their width is the depth), the sample count, the symbol, then
// "(in Library)" and addresses.

const text = readFileSync(file, "utf8");
const graphAt = text.indexOf("Call graph:");
const graphEnd = text.indexOf("\nTotal number in stack");
if (graphAt < 0) {
  console.error(`No call graph in ${file}`);
  process.exit(1);
}
const lines = text.slice(graphAt, graphEnd > 0 ? graphEnd : undefined).split("\n").slice(1);
const processName = (text.match(/^Process:\s+(.+?)\s+\[\d+\]/m) || [])[1] || "Eleven";

function parseFrame(line) {
  const m = line.match(/^([\s+!:|]*)(\d+)\s+(.*)$/);
  if (!m) return null;
  const rest = m[3];
  const lib = (rest.match(/\(in ([^)]+)\)/) || [])[1] || "";
  const symbol = rest.replace(/\s+\(in [^)]+\).*$/, "").replace(/\s+\+\s+\d+.*$/, "").trim();
  return { depth: m[1].length, count: Number(m[2]), symbol, lib };
}

// The main thread's frames as a flat list with parent links.
const main = [];
let inMain = false;
let mainTotal = 0;
const stack = [];
for (const line of lines) {
  const f = parseFrame(line);
  if (!f) continue;
  if (f.depth <= 4 && /^Thread_\d+/.test(f.symbol)) {
    inMain = /Main Thread|com\.apple\.main-thread/.test(line);
    if (inMain) mainTotal = f.count;
    stack.length = 0;
    continue;
  }
  if (!inMain) continue;
  while (stack.length && stack[stack.length - 1].depth >= f.depth) stack.pop();
  f.parent = stack[stack.length - 1];
  f.children = 0;
  if (f.parent) f.parent.children += 1;
  main.push(f);
  stack.push(f);
}
if (!mainTotal) {
  console.error("Couldn't find the main thread in the sample.");
  process.exit(1);
}

// Idle = the main thread parked in the run loop's kernel wait.
const idle = main.filter((f) => f.children === 0 && /^mach_msg2?_trap$/.test(f.symbol))
  .reduce((n, f) => n + f.count, 0);

const short = (s) => s.replace(/<[^<>]*(?:<[^<>]*>[^<>]*)*>/g, "<…>").slice(0, 110);

// Inclusive cost per symbol among `frames`, counting a recursive symbol once
// (only where no ancestor has the same symbol).
function inclusive(frames) {
  const totals = new Map();
  for (const f of frames) {
    let a = f.parent, recursive = false;
    while (a) {
      if (a.symbol === f.symbol) { recursive = true; break; }
      a = a.parent;
    }
    if (!recursive) totals.set(f.symbol, (totals.get(f.symbol) || 0) + f.count);
  }
  return [...totals].sort((a, b) => b[1] - a[1]);
}

const pct = (n) => `${((n / mainTotal) * 100).toFixed(1).padStart(5)}%`;
const show = (title, rows) => {
  console.log(`\n${title}`);
  if (!rows.length) return console.log("  (none)");
  for (const [sym, n] of rows.slice(0, top)) console.log(`  ${pct(n)}  ${short(sym)}`);
};
// The run loop's root chain (main, App.main, runApp…) is ~100% of every
// sample and says nothing — drop it from the inclusive listings.
const belowRoot = (rows) => rows.filter(([, n]) => n < mainTotal * 0.995);

console.log(`\n${processName} — main thread: ${mainTotal} samples, ` +
  `${(((mainTotal - idle) / mainTotal) * 100).toFixed(0)}% busy (${file})`);

const appLib = (lib) => lib === processName || lib.startsWith("Eleven") || lib === "LChatCore";
show("Heaviest app frames (inclusive):", belowRoot(inclusive(main.filter((f) => appLib(f.lib)))));
show("Heaviest SwiftUI / AttributeGraph frames (inclusive):",
     belowRoot(inclusive(main.filter((f) => /^(SwiftUI|SwiftUICore|AttributeGraph)$/.test(f.lib)))));

// PreferenceKey reduces running beneath a preference combiner. #1572's tooltip
// walk sat under PairPreferenceCombiner (the feed's VStack), the drop walk
// under DynamicPreferenceCombiner (a ForEach) — so any combiner counts.
const underCombiner = (f) => {
  for (let a = f.parent; a; a = a.parent) if (a.symbol.includes("PreferenceCombiner")) return true;
  return false;
};
const keyOf = (sym) => {
  if (!sym.includes("reduce(value:nextValue:)")) return null;
  const conf = sym.match(/in conformance\s+([\w.]+)/);
  if (conf) return conf[1];
  const stat = sym.match(/static\s+([\w.]+)\.reduce\(value:nextValue:\)/);
  return stat ? stat[1] : null;
};
const reduces = new Map();
for (const f of main) {
  const key = keyOf(f.symbol);
  if (!key || !underCombiner(f)) continue;
  // Count each key once per path (a witness thunk calling the static reduce
  // is the same work).
  let a = f.parent, dup = false;
  while (a) { if (keyOf(a.symbol) === key) { dup = true; break; } a = a.parent; }
  if (!dup) reduces.set(key, (reduces.get(key) || 0) + f.count);
}
show("PreferenceKey reduce() under a preference combiner (a key combined across many views):",
     [...reduces].sort((a, b) => b[1] - a[1]));

if (args.includes("--keep") || opt("--file")) console.log(`\nFull sample: ${file}`);
else rmSync(file, { force: true });
