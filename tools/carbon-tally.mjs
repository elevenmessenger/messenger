#!/usr/bin/env node
// 🤖 Accrue the public AI-build carbon tally (web/status/carbon.json) from
// local Claude Code transcripts — multi-contributor.
//
// The tally is the running estimate of the CO₂e cost of the LLM tokens spent
// building this app (methodology + error bars: docs/comparison-carbon.md).
// Claude Code writes per-session JSONL transcripts with exact token usage
// under ~/.claude/projects/<sanitized-checkout-path>/ (and, for Paseo-launched
// sessions, ~/.paseo/zerosub/homes/*/projects/; more via
// LCHAT_CARBON_TRANSCRIPT_ROOTS); those transcripts are
// PRUNED after roughly a week, so this must run at least weekly on EVERY
// contributor machine or its tokens are lost to the ledger (an unmeasured gap
// has to be extrapolated by hand). A SessionStart hook in .claude/settings.json
// runs `check` so agent sessions get nudged automatically when stale.
//
//   node tools/carbon-tally.mjs            # print the would-be entry (dry run)
//   node tools/carbon-tally.mjs --write    # append it + recompute totals
//   node tools/carbon-tally.mjs check      # fast staleness nudge (the hook);
//                                          # prints only when stale, always exit 0
//
// Each machine contributes entries under a stable anonymous `source` label (a
// name-pair hashed from user@host, same style as the fleet's box labels — the
// tally is PUBLIC, and the dashboards' rule is no hostnames, ever; override
// with LCHAT_CARBON_SOURCE). Cutoffs are per-source: a run counts only usage
// newer than this source's last entry, consulting BOTH the working tree and
// origin/main's copy, so re-runs and parallel branches never double-count.
// Residual race: two unmerged branches accruing the same window — the contract
// test's per-source overlap check catches it at merge; keep tally commits in
// tiny, promptly-merged PRs.
import { readFileSync, writeFileSync, readdirSync, existsSync, realpathSync } from "node:fs";
import { execSync } from "node:child_process";
import { join } from "node:path";
import os from "node:os";

const mode = process.argv.includes("check") ? "check" : process.argv.includes("--write") ? "write" : "dry";
const STALE_DAYS = Number(process.env.LCHAT_CARBON_STALE_DAYS || 3);

const git = (args) => execSync("git " + args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });

// Stable, public-safe source label for this machine: never a hostname (the
// dashboards' privacy rule) — a name-pair hashed from user@host, recognisable
// to the contributor (run the tool: it prints yours) and meaningless outside.
const NAMES = ["ada", "grace", "alan", "edsger", "radia", "hedy", "katherine", "margaret",
  "linus", "barbara", "donald", "hypatia", "annie", "vint", "niklaus", "frances"];
const DOINGS = ["stargazing", "whistling", "humming", "sketching", "wandering", "gardening",
  "juggling", "sailing", "painting", "daydreaming", "tinkering", "strolling", "fiddling",
  "doodling", "pottering", "moseying"];
function sourceLabel() {
  if (process.env.LCHAT_CARBON_SOURCE) return process.env.LCHAT_CARBON_SOURCE;
  const seed = os.userInfo().username + "@" + os.hostname().split(".")[0];
  let h = 2166136261; // FNV-1a
  for (const c of seed) { h ^= c.codePointAt(0); h = Math.imul(h, 16777619) >>> 0; }
  return NAMES[h % NAMES.length] + "-" + DOINGS[(h >>> 4) % DOINGS.length];
}
const source = sourceLabel();

// The main checkout's path names the transcript dir — resolve it even when
// run from a worktree, and prefix-match so worktree sessions count too.
const repoRoot = join(git("rev-parse --path-format=absolute --git-common-dir").trim(), "..");
const sanitized = repoRoot.replace(/[^a-zA-Z0-9]/g, "-");

// The tally in the checkout this script runs from is the one appended to; the
// per-source cutoff also consults origin/main's copy, so a fresh branch can't
// re-count a window another branch already merged.
const tallyPath = join(process.cwd(), "web/status/carbon.json");
if (!existsSync(tallyPath)) {
  console.error("missing " + tallyPath + " — run from the repo root");
  process.exit(mode === "check" ? 0 : 1);
}
const tally = JSON.parse(readFileSync(tallyPath, "utf8"));
// The published carbon.json is { updated_at, methodology, built:{…}, run:{…} }:
// `built` is this ledger (accrued here), `run` is a live operational block the
// status publisher injects at upload (never written by this tool). We only ever
// touch `built`. A pre-nesting flat tally is migrated in place so old checkouts
// still accrue cleanly.
if (!tally.built) {
  tally.built = {
    unit: tally.unit,
    factors_mg_co2e_per_output_token: tally.factors_mg_co2e_per_output_token,
    not_counted: tally.not_counted,
    entries: tally.entries || [],
    totals: tally.totals,
  };
  for (const k of ["unit", "factors_mg_co2e_per_output_token", "not_counted", "entries", "totals"]) delete tally[k];
}
const built = tally.built;
let mainEntries = [];
// origin/main may still be flat (pre-nesting) or already nested — handle both.
try { const m = JSON.parse(git("show origin/main:web/status/carbon.json")); mainEntries = (m.built ? m.built.entries : m.entries) || []; } catch {}
const known = [...built.entries, ...mainEntries];
const cutoff = Math.max(0, ...known.filter((e) => e.source === source).map((e) => Date.parse(e.period_end)));

if (mode === "check") {
  // Fast path for the SessionStart hook: no transcript sweep, print only when
  // stale (stdout lands in the agent's context), never fail the session.
  const days = cutoff ? (Date.now() - cutoff) / 86400e3 : Infinity;
  if (days > STALE_DAYS) {
    const age = cutoff ? "last entry from this machine (" + source + ") is " + Math.floor(days) + " days old"
      : "no entries yet from this machine (" + source + ")";
    console.log("Carbon tally is stale: " + age + ". Local transcripts prune after ~a week, so, " +
      "when convenient this session, accrue it: run `node tools/carbon-tally.mjs --write`, commit " +
      "web/status/carbon.json (a tiny standalone PR, merged promptly), and copy it to the router box's " +
      "status-pages dir (docs/status.md § Keeping the carbon tally accruing).");
  }
  process.exit(0);
}

// Every place Claude Code may have written transcripts: the default
// ~/.claude/projects, each Paseo-launched home (~/.paseo/zerosub/homes/*/
// projects, often a symlink back to the default), and any extra roots in
// LCHAT_CARBON_TRANSCRIPT_ROOTS (colon-separated). Roots, dirs and files are
// deduped by real path, and messages by the same message-id/request-id key as
// ever, so a session reachable from several roots still counts once.
const real = (p) => { try { return realpathSync(p); } catch { return null; } };
const roots = [join(os.homedir(), ".claude", "projects")];
const paseoHomes = join(os.homedir(), ".paseo", "zerosub", "homes");
if (existsSync(paseoHomes)) for (const h of readdirSync(paseoHomes)) roots.push(join(paseoHomes, h, "projects"));
for (const r of (process.env.LCHAT_CARBON_TRANSCRIPT_ROOTS || "").split(":")) if (r) roots.push(r);
const dirs = new Set();
for (const root of new Set(roots.map(real).filter(Boolean))) {
  for (const d of readdirSync(root).filter((n) => n.startsWith(sanitized))) {
    const p = real(join(root, d));
    if (p) dirs.add(p);
  }
}
if (!dirs.size) {
  console.error("no transcript dirs under " + roots.join(", ") + " match " + sanitized);
  process.exit(1);
}
// Transcripts are the *.jsonl at a dir's top level plus subagent transcripts.
// Claude Code used to write subagents as top-level agent-*.jsonl (counted
// here from the start); it now nests them under <session>/subagents/, so
// reading that too keeps the same coverage, not a wider one.
function transcripts(dir) {
  const out = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isFile() && e.name.endsWith(".jsonl")) out.push(p);
    else if (e.isDirectory() && existsSync(join(p, "subagents"))) {
      for (const f of readdirSync(join(p, "subagents"))) if (f.endsWith(".jsonl")) out.push(join(p, "subagents", f));
    }
  }
  return out;
}
const files = new Set();
for (const dir of dirs) for (const f of transcripts(dir)) files.add(real(f) || f);

// Optional upper bound: usage after LCHAT_CARBON_UNTIL (ISO time) is left to
// whatever counts it next, e.g. Amadan's carbon register from its ledger-init.
const until = process.env.LCHAT_CARBON_UNTIL ? Date.parse(process.env.LCHAT_CARBON_UNTIL) : Infinity;
if (Number.isNaN(until)) { console.error("LCHAT_CARBON_UNTIL is not a date"); process.exit(1); }

const seen = new Set();
const byModel = new Map();
let out = 0, fresh = 0, cacheRead = 0, noTs = 0;
let tsMin = Infinity, tsMax = -Infinity;
const contributing = new Set(); // session ids (a subagent shares its parent's)
for (const path of files) {
  for (const line of readFileSync(path, "utf8").split("\n")) {
    if (!line) continue;
    let j;
    try { j = JSON.parse(line); } catch { continue; }
    const m = j.message;
    const u = m && m.usage;
    if (!u) continue;
    const ts = Date.parse(j.timestamp || "");
    if (Number.isNaN(ts)) { noTs++; continue; } // dateless usage can't be windowed — skipped, reported below
    if (ts <= cutoff || ts > until) continue;
    const key = (m.id || "") + "/" + (j.requestId || "");
    if (key !== "/" && seen.has(key)) continue;
    seen.add(key);
    contributing.add(j.sessionId || path);
    tsMin = Math.min(tsMin, ts);
    tsMax = Math.max(tsMax, ts);
    out += u.output_tokens || 0;
    fresh += (u.input_tokens || 0) + (u.cache_creation_input_tokens || 0);
    cacheRead += u.cache_read_input_tokens || 0;
    const model = m.model || "unknown";
    byModel.set(model, (byModel.get(model) || 0) + (u.output_tokens || 0));
  }
}

if (out === 0) {
  console.error("nothing newer than " + new Date(cutoff).toISOString() + " for " + source + " — tally already up to date");
  process.exit(0);
}
if (noTs) console.error("note: skipped " + noTs + " usage lines without timestamps");

const factors = built.factors_mg_co2e_per_output_token;
const kg = (f) => Math.round((out * f) / 1e6 * 10) / 10; // mg → kg, 1 decimal
const entry = {
  period_start: new Date(tsMin).toISOString(),
  period_end: new Date(tsMax).toISOString(),
  source,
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

console.error("source: " + source + "  ·  output tokens by model:");
for (const [model, n] of [...byModel].sort((a, b) => b[1] - a[1])) {
  console.error("  " + model + ": " + n.toLocaleString());
}
console.log(JSON.stringify(entry, null, 2));

if (mode === "write") {
  built.entries.push(entry);
  const sum = (pick) => Math.round(built.entries.reduce((a, e) => a + pick(e), 0) * 10) / 10;
  built.totals = {
    output_tokens: built.entries.reduce((a, e) => a + e.output_tokens, 0),
    kg_low: sum((e) => e.kg_low),
    kg_central: sum((e) => e.kg_central),
    kg_high: sum((e) => e.kg_high),
  };
  tally.updated_at = new Date(Math.max(...built.entries.map((e) => Date.parse(e.period_end)))).toISOString();
  writeFileSync(tallyPath, JSON.stringify(tally, null, 2) + "\n");
  console.error("appended to " + tallyPath + " — built totals now " + built.totals.kg_central + " kg central (" +
    built.totals.kg_low + "–" + built.totals.kg_high + ")");
} else {
  console.error("dry run — pass --write to append");
}
