// 🤖 mac-report — the reporting half of `./tools/dev perf mac`
// (docs/performance.md). tools/dev runs the FeedPerfScenarios tests; this
// file turns their output into something a person reads:
//
//   1. parsePerfLines — every `PERF {json}` line the tests printed.
//   2. a table: scenario × theme × layout × rows → main-thread CPU ms and the
//      counts (rows built, rows measured, feed passes, gather filters).
//   3. one JSON record per run appended to a LOCAL history file — never
//      committed, so there are no shared baseline numbers to go stale:
//      <git common dir>/lchat-perf/mac-history.jsonl (shared by every
//      worktree of this clone, so a run on main and a run on a branch
//      checked out elsewhere compare), or $LCHAT_PERF_HISTORY.
//   4. the delta against earlier runs on this machine, reading by reading:
//      each reading compares with the latest earlier run that HAS it (a
//      narrowed run does not hide the rest), preferring runs with no
//      uncommitted changes; --against <sha> restricts that to one commit.
//
// CPU numbers are only comparable on one machine, in one build configuration
// (Debug), with nothing heavy running beside them; the counts are comparable
// anywhere.

import { execFileSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import path from "node:path";

export function parsePerfLines(stdout) {
  const out = [];
  for (const line of stdout.split("\n")) {
    const at = line.indexOf("PERF {");
    if (at < 0) continue;
    try {
      out.push(JSON.parse(line.slice(at + 5)));
    } catch {
      // a line the host's logging interleaved with — skip it
    }
  }
  return out;
}

const keyOf = (r) => [r.scenario, r.theme, r.layout, r.rows, r.chrome ? "chrome" : "bare"].join("|");

function sh(cmd, args, cwd) {
  try {
    return execFileSync(cmd, args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return "";
  }
}

export function historyPath(repoRoot) {
  if (process.env.LCHAT_PERF_HISTORY) return process.env.LCHAT_PERF_HISTORY;
  const common = sh("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"], repoRoot);
  return path.join(common || path.join(repoRoot, ".git"), "lchat-perf", "mac-history.jsonl");
}

export function runContext(repoRoot) {
  return {
    at: new Date().toISOString(),
    sha: sh("git", ["rev-parse", "--short=10", "HEAD"], repoRoot),
    branch: sh("git", ["rev-parse", "--abbrev-ref", "HEAD"], repoRoot),
    // Uncommitted changes make the sha a lie — say so in the record. (Not
    // Package.resolved: every xcodebuild rewrites it, so it reads "changed"
    // after the first build.)
    dirty: sh("git", ["status", "--porcelain", "--untracked-files=no"], repoRoot).split("\n")
      .some((l) => l.trim() && !l.endsWith("ios/LChatCore/Package.resolved")),
    machine: sh("sysctl", ["-n", "hw.model"]),
    cpu: sh("sysctl", ["-n", "machdep.cpu.brand_string"]),
    os: sh("sw_vers", ["-productVersion"]),
    config: "Debug",
  };
}

function readHistory(file) {
  if (!existsSync(file)) return [];
  return readFileSync(file, "utf8").split("\n").filter(Boolean).flatMap((l) => {
    try { return [JSON.parse(l)]; } catch { return []; }
  });
}

// Per reading key, the earlier result to compare with: the latest run on this
// machine model that has it, a clean (non-dirty) run beating a dirty one;
// with --against <sha prefix>, only that commit's runs.
function baselines(history, ctx, against) {
  const runs = history.filter((h) => h.machine === ctx.machine &&
    (!against || (h.sha || "").startsWith(against)));
  const byKey = new Map();
  for (const run of runs) {
    for (const r of run.results || []) {
      const had = byKey.get(keyOf(r));
      if (!had || !run.dirty || had.run.dirty) byKey.set(keyOf(r), { r, run });
    }
  }
  return byKey;
}

const pad = (s, n) => String(s).padEnd(n);
const lpad = (s, n) => String(s).padStart(n);

function delta(now, then) {
  if (then == null || !Number.isFinite(then) || then === 0) return "";
  const pct = ((now - then) / then) * 100;
  return `${pct >= 0 ? "+" : ""}${pct.toFixed(0)}%`;
}

export function printTable(results, prevByKey) {
  const prev = new Map([...prevByKey].map(([k, v]) => [k, v.r]));
  const head = [pad("scenario", 12), pad("theme", 8), pad("layout", 7), lpad("rows", 5),
    pad(" chrome", 7), lpad("cpu ms", 9), lpad("Δcpu", 6), lpad("rows built", 11), lpad("Δ", 5),
    lpad("measured", 9), lpad("passes", 7), lpad("filters", 8)].join(" ");
  console.log(head);
  console.log("-".repeat(head.length));
  const order = (r) => [r.theme, r.layout, r.chrome ? 1 : 0, r.scenario, r.rows].join("|");
  for (const r of [...results].sort((a, b) => order(a).localeCompare(order(b)))) {
    const p = prev.get(keyOf(r));
    const dRows = p ? r.rowBodies - p.rowBodies : null;
    console.log([pad(r.scenario, 12), pad(r.theme, 8), pad(r.layout, 7), lpad(r.rows, 5),
      pad(r.chrome ? " yes" : " no", 7), lpad(r.cpuMs.toFixed(1), 9), lpad(delta(r.cpuMs, p?.cpuMs), 6),
      lpad(r.rowBodies, 11), lpad(dRows == null ? "" : (dRows > 0 ? `+${dRows}` : `${dRows}`), 5),
      lpad(r.measured ?? "", 9), lpad(r.feedPasses, 7), lpad(r.gatherFilters, 8)].join(" "));
  }
}

// The 1,000 ÷ 200 row ratio per scenario — the machine-independent "does it
// scale with loaded history" reading (≈1 = no, ≈5 = linearly).
export function printRatios(results) {
  const by = new Map(results.map((r) => [keyOf(r), r]));
  const lines = [];
  for (const r of results) {
    if (r.rows !== 1000) continue;
    const small = by.get(keyOf({ ...r, rows: 200 }));
    if (!small || small.cpuMs <= 0) continue;
    lines.push(`  ${pad(r.scenario, 12)} ${pad(r.theme, 8)} ${pad(r.layout, 7)}${r.chrome ? "" : " (bare)"}` +
      `  cpu ×${(r.cpuMs / small.cpuMs).toFixed(2)}` +
      (small.rowBodies > 0 ? `   rows built ×${(r.rowBodies / small.rowBodies).toFixed(2)}` : "") +
      (small.measured > 0 ? `   measured ×${(r.measured / small.measured).toFixed(2)}` : ""));
  }
  if (!lines.length) return;
  console.log("\n1,000 rows ÷ 200 rows:");
  console.log(lines.join("\n"));
}

export function recordAndReport(repoRoot, results, { ctx, against, tests } = {}) {
  const file = historyPath(repoRoot);
  ctx = ctx || runContext(repoRoot);
  const prev = baselines(readHistory(file), ctx, against);
  console.log(`\n${ctx.branch} @ ${ctx.sha}${ctx.dirty ? " (dirty)" : ""} — ${ctx.machine}, ${ctx.config}`);
  // Which earlier runs the Δ column draws on (usually just one).
  const used = new Map();
  for (const r of results) {
    const p = prev.get(keyOf(r));
    if (p) used.set(p.run.at, p.run);
  }
  if (used.size) {
    for (const run of used.values()) {
      console.log(`Δ vs ${run.branch} @ ${run.sha}${run.dirty ? " (dirty)" : ""}, ${run.at}`);
    }
  } else {
    console.log(against ? `(no earlier run of ${against} on this machine — no delta)`
      : "(first run on this machine — no delta; run again on another commit to compare)");
  }
  console.log("");
  printTable(results, prev);
  printRatios(results);
  mkdirSync(path.dirname(file), { recursive: true });
  appendFileSync(file, JSON.stringify({ ...ctx, tests, results }) + "\n");
  console.log(`\nRecorded in ${file}`);
}
