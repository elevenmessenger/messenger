#!/usr/bin/env node
// 🤖 Accrue the public AI-build carbon tally (web/status/carbon.json) from
// local Claude Code transcripts.
//
// The tally is the running estimate of the CO₂e cost of the LLM tokens spent
// building this app (methodology + error bars: docs/comparison-carbon.md).
// Claude Code writes per-session JSONL transcripts with exact token usage
// under ~/.claude/projects/<sanitized-checkout-path>/; those transcripts are
// PRUNED after roughly a week, so this must run at least weekly or the tokens
// are lost to the ledger (an unmeasured gap has to be extrapolated by hand).
//
//   node tools/carbon-tally.mjs            # print the would-be entry (dry run)
//   node tools/carbon-tally.mjs --write    # append it + recompute totals
//
// It counts only usage newer than the last entry's period_end, so repeated
// runs never double-count. After --write: commit the tally, then copy
// web/status/carbon.{html,json} to the router box's status-pages dir (see
// docs/status.md § install) so the dashboards pick it up.
import { readFileSync, writeFileSync, readdirSync, existsSync } from "node:fs";
import { execSync } from "node:child_process";
import { join } from "node:path";
import os from "node:os";

const write = process.argv.includes("--write");

// The main checkout's path names the transcript dir — resolve it even when
// run from a worktree, and prefix-match so worktree sessions count too.
const gitCommon = execSync("git rev-parse --path-format=absolute --git-common-dir", { encoding: "utf8" }).trim();
const repoRoot = join(gitCommon, "..");
const sanitized = repoRoot.replace(/[^a-zA-Z0-9]/g, "-");
const projectsDir = join(os.homedir(), ".claude", "projects");
const dirs = readdirSync(projectsDir).filter((d) => d.startsWith(sanitized)).map((d) => join(projectsDir, d));
if (!dirs.length) {
  console.error("no transcript dirs under " + projectsDir + " match " + sanitized);
  process.exit(1);
}

// The tally in the checkout this script runs from is the one appended to.
const tallyPath = join(process.cwd(), "web/status/carbon.json");
if (!existsSync(tallyPath)) {
  console.error("missing " + tallyPath + " — run from the repo root");
  process.exit(1);
}
const tally = JSON.parse(readFileSync(tallyPath, "utf8"));
const factors = tally.factors_mg_co2e_per_output_token;
const cutoff = tally.entries.length
  ? Math.max(...tally.entries.map((e) => Date.parse(e.period_end)))
  : 0;

const seen = new Set();
const byModel = new Map();
let out = 0, fresh = 0, cacheRead = 0, noTs = 0;
let tsMin = Infinity, tsMax = -Infinity;
const contributing = new Set();
for (const dir of dirs) {
  for (const f of readdirSync(dir).filter((n) => n.endsWith(".jsonl"))) {
    const path = join(dir, f);
    for (const line of readFileSync(path, "utf8").split("\n")) {
      if (!line) continue;
      let j;
      try { j = JSON.parse(line); } catch { continue; }
      const m = j.message;
      const u = m && m.usage;
      if (!u) continue;
      const ts = Date.parse(j.timestamp || "");
      if (Number.isNaN(ts)) { noTs++; continue; } // dateless usage can't be windowed — skipped, reported below
      if (ts <= cutoff) continue;
      const key = (m.id || "") + "/" + (j.requestId || "");
      if (key !== "/" && seen.has(key)) continue;
      seen.add(key);
      contributing.add(path);
      tsMin = Math.min(tsMin, ts);
      tsMax = Math.max(tsMax, ts);
      out += u.output_tokens || 0;
      fresh += (u.input_tokens || 0) + (u.cache_creation_input_tokens || 0);
      cacheRead += u.cache_read_input_tokens || 0;
      const model = m.model || "unknown";
      byModel.set(model, (byModel.get(model) || 0) + (u.output_tokens || 0));
    }
  }
}

if (out === 0) {
  console.error("nothing newer than " + new Date(cutoff).toISOString() + " — tally already up to date");
  process.exit(0);
}
if (noTs) console.error("note: skipped " + noTs + " usage lines without timestamps");

const kg = (f) => Math.round((out * f) / 1e6 * 10) / 10; // mg → kg, 1 decimal
const entry = {
  period_start: new Date(tsMin).toISOString(),
  period_end: new Date(tsMax).toISOString(),
  basis: "measured",
  sessions: contributing.size,
  output_tokens: out,
  fresh_input_tokens: fresh,
  cache_read_tokens: cacheRead,
  kg_low: kg(factors.low),
  kg_central: kg(factors.central),
  kg_high: kg(factors.high),
  note: "local Claude Code transcripts, one dev machine",
};

console.error("output tokens by model:");
for (const [model, n] of [...byModel].sort((a, b) => b[1] - a[1])) {
  console.error("  " + model + ": " + n.toLocaleString());
}
console.log(JSON.stringify(entry, null, 2));

if (write) {
  tally.entries.push(entry);
  const sum = (pick) => Math.round(tally.entries.reduce((a, e) => a + pick(e), 0) * 10) / 10;
  tally.totals = {
    output_tokens: tally.entries.reduce((a, e) => a + e.output_tokens, 0),
    kg_low: sum((e) => e.kg_low),
    kg_central: sum((e) => e.kg_central),
    kg_high: sum((e) => e.kg_high),
  };
  tally.updated_at = entry.period_end;
  writeFileSync(tallyPath, JSON.stringify(tally, null, 2) + "\n");
  console.error("appended to " + tallyPath + " — totals now " + tally.totals.kg_central + " kg central (" +
    tally.totals.kg_low + "–" + tally.totals.kg_high + ")");
} else {
  console.error("dry run — pass --write to append");
}
