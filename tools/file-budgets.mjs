#!/usr/bin/env node
// 🤖 file-budgets — a line ceiling for every source file, ratcheting down.
//
// Why: shell.js was split from ~12,000 lines to ~7,800 in July 2026 and grew
// back to ~9,400 within five months; home.js went from ~1,400 to ~6,800 in
// the same window. Splitting files works, but without a ceiling new code
// lands in whichever file is already open. So:
//
//   - A source file may be at most LIMIT lines (aim for ~500).
//   - A file already over LIMIT is listed in tools/file-budgets.json with the
//     size it had when listed. It may shrink, never grow.
//   - When a file shrinks, `--tighten` lowers its budget to the new size (and
//     drops it once it is back under LIMIT), so the ceiling follows it down.
//
// "Source" = tracked .go/.js/.mjs/.cjs/.swift files, minus vendored code,
// tests and test data (see SKIP). Lines are counted like `wc -l`.
//
// Usage:
//   node tools/file-budgets.mjs            # check (exit 1 on a breach)
//   node tools/file-budgets.mjs --tighten  # lower budgets to current sizes
//
// The check also runs in `npm test` (test/file-budgets.test.mjs). A breach
// means: move the new code into its own module, don't raise the budget.
// Splits go along real seams (a section, a responsibility), not at a line
// number; docs/shell-modules.md has the method.

import { readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

export const LIMIT = 1000;

const SOURCE = /\.(go|js|mjs|cjs|swift)$/;
// Vendored code, tests and test data are not ours to split / not shipped.
const SKIP = [
  /(^|\/)vendor\//,
  /_test\.go$/,
  /\.test\.(m|c)?js$/,
  /(^|\/)test\//,
  /(^|\/)testdata\//,
  /[A-Za-z]*Tests\//, // Xcode test targets (LChatCoreTests/, LChatUITests/, …)
];

export function isBudgeted(path) {
  return SOURCE.test(path) && !SKIP.some((re) => re.test(path));
}

export function countLines(text) {
  let n = 0;
  for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) n++;
  return n;
}

// sizes: { path: lines } for every budgeted file. budgets: { path: lines }.
// Returns human-readable problems; empty means pass.
export function check(sizes, budgets, limit = LIMIT) {
  const problems = [];
  for (const [path, lines] of Object.entries(sizes)) {
    const budget = budgets[path];
    if (budget === undefined) {
      if (lines > limit) {
        problems.push(`${path}: ${lines} lines, over the ${limit}-line limit. Move the new code into its own module.`);
      }
    } else if (lines > budget) {
      problems.push(`${path}: ${lines} lines, over its budget of ${budget}. It may shrink, never grow: move the new code into its own module.`);
    }
  }
  for (const path of Object.keys(budgets)) {
    if (!(path in sizes)) problems.push(`${path}: listed in tools/file-budgets.json but no longer exists. Run --tighten.`);
  }
  return problems;
}

// New budgets: each listed file's budget falls to its current size; files
// back under the limit (or gone) leave the list. Budgets never rise here.
export function tighten(sizes, budgets, limit = LIMIT) {
  const out = {};
  for (const [path, budget] of Object.entries(budgets)) {
    const lines = sizes[path];
    if (lines === undefined || lines <= limit) continue;
    out[path] = Math.min(budget, lines);
  }
  return out;
}

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
export const BUDGETS_FILE = join(ROOT, "tools", "file-budgets.json");

export function currentSizes(root = ROOT) {
  const files = execFileSync("git", ["ls-files", "-z"], { cwd: root, encoding: "utf8" })
    .split("\0")
    .filter((p) => p && isBudgeted(p));
  const sizes = {};
  for (const p of files) {
    let text;
    try { text = readFileSync(join(root, p), "utf8"); } catch { continue; } // deleted, not yet staged
    sizes[p] = countLines(text);
  }
  return sizes;
}

export function loadBudgets() {
  return JSON.parse(readFileSync(BUDGETS_FILE, "utf8")).files;
}

function writeBudgets(files) {
  const sorted = Object.fromEntries(Object.entries(files).sort(([a], [b]) => a.localeCompare(b)));
  const doc = {
    "//": "Line budgets for files already over the limit. Shrink-only: see tools/file-budgets.mjs.",
    limit: LIMIT,
    files: sorted,
  };
  writeFileSync(BUDGETS_FILE, JSON.stringify(doc, null, 2) + "\n");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const sizes = currentSizes();
  const budgets = loadBudgets();
  if (process.argv.includes("--tighten")) {
    const next = tighten(sizes, budgets);
    writeBudgets(next);
    const dropped = Object.keys(budgets).filter((p) => !(p in next));
    const lowered = Object.keys(next).filter((p) => next[p] < budgets[p]);
    console.log(`file-budgets: ${lowered.length.toLocaleString()} lowered, ${dropped.length.toLocaleString()} dropped`);
    for (const p of lowered) console.log(`  ${p}: ${budgets[p]} → ${next[p]}`);
    for (const p of dropped) console.log(`  ${p}: dropped`);
  } else {
    const problems = check(sizes, budgets);
    for (const p of problems) console.error(p);
    if (problems.length) process.exit(1);
    console.log(`file-budgets: ${Object.keys(sizes).length.toLocaleString()} files within budget`);
  }
}
