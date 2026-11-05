#!/usr/bin/env node
// 🤖 size-budget.mjs — the file-size ratchet (docs/code-hygiene.md).
//
// Every tracked source file (.go .js .mjs .swift) has a line budget. Files
// that were already over it when the ratchet landed are grandfathered in
// tools/size-budget.json at their size on that day, and may shrink but never
// grow. Nothing else may cross the budget.
//
//   node tools/size-budget.mjs           check; exit 1 on any violation
//   node tools/size-budget.mjs --write   re-record the grandfathered sizes
//
// --write is the deliberate escape hatch: it shows up in the PR diff as a
// grown number next to a file name, which is the conversation we want a
// reviewer to have. It also drops files that have come back under budget.
//
// Plain Node, no dependencies, readable in one sitting — the second rule.
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const BASELINE = join(ROOT, "tools", "size-budget.json");

export const BUDGET = 1000;      // source files
export const TEST_BUDGET = 2000; // test files: long tables of cases are fine

// Third-party code we don't own the shape of.
const EXCLUDE = [/^web\/static\/vendor\//, /(^|\/)node_modules\//, /\.min\.js$/];

export function isTest(path) {
  return /_test\.go$/.test(path) || /\.test\.mjs$/.test(path) ||
    /(^|\/)test\//.test(path) || /Tests?\//.test(path) || /Tests\.swift$/.test(path);
}

export function budgetFor(path) {
  return isTest(path) ? TEST_BUDGET : BUDGET;
}

export function sourceFiles(root = ROOT) {
  const out = execFileSync("git", ["ls-files", "-z", "*.go", "*.js", "*.mjs", "*.swift"],
    { cwd: root, encoding: "utf8", maxBuffer: 64 << 20 });
  return out.split("\0").filter((p) => p && !EXCLUDE.some((re) => re.test(p)));
}

export function lineCount(path, root = ROOT) {
  const text = readFileSync(join(root, path), "utf8");
  let n = 0;
  for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) n++;
  return text.length && !text.endsWith("\n") ? n + 1 : n;
}

// Pure: sizes + grandfathered baseline → violations and housekeeping notes.
export function evaluate(sizes, baseline) {
  const violations = [];
  const notes = [];
  for (const [path, lines] of Object.entries(sizes)) {
    const budget = budgetFor(path);
    const allowed = baseline[path];
    if (allowed === undefined) {
      if (lines > budget) {
        violations.push(`${path}: ${lines.toLocaleString()} lines — over the ` +
          `${budget.toLocaleString()}-line budget. Split it (docs/code-hygiene.md).`);
      }
    } else if (lines > allowed) {
      violations.push(`${path}: grew to ${lines.toLocaleString()} lines (grandfathered ` +
        `at ${allowed.toLocaleString()}). Extract at least what you added.`);
    } else if (lines <= budget) {
      notes.push(`${path} is back under budget — drop it from tools/size-budget.json ` +
        `(node tools/size-budget.mjs --write).`);
    }
  }
  for (const path of Object.keys(baseline)) {
    if (!(path in sizes)) notes.push(`${path} is gone — drop it from tools/size-budget.json.`);
  }
  return { violations, notes };
}

function measure() {
  const sizes = {};
  for (const p of sourceFiles()) sizes[p] = lineCount(p);
  return sizes;
}

function main() {
  const sizes = measure();
  if (process.argv.includes("--write")) {
    const over = Object.keys(sizes).filter((p) => sizes[p] > budgetFor(p)).sort();
    const baseline = Object.fromEntries(over.map((p) => [p, sizes[p]]));
    writeFileSync(BASELINE, JSON.stringify(baseline, null, 2) + "\n");
    console.log(`size-budget: recorded ${over.length} grandfathered file` +
      `${over.length === 1 ? "" : "s"} in tools/size-budget.json`);
    return;
  }
  const baseline = JSON.parse(readFileSync(BASELINE, "utf8"));
  const { violations, notes } = evaluate(sizes, baseline);
  for (const n of notes) console.log(`note: ${n}`);
  for (const v of violations) console.error(`✗ ${v}`);
  if (violations.length) process.exit(1);
  console.log(`size-budget: ${Object.keys(sizes).length.toLocaleString()} files within budget`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main();
