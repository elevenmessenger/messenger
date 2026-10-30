// 🤖 size-budget.test.mjs — the file-size ratchet's rules, then the repo
// itself against them (tools/size-budget.mjs, docs/code-hygiene.md).
import { test } from "node:test";
import assert from "node:assert";
import { readFileSync } from "node:fs";
import { BUDGET, TEST_BUDGET, budgetFor, evaluate, lineCount, sourceFiles } from "../tools/size-budget.mjs";

test("a new file over budget fails", () => {
  const { violations } = evaluate({ "a.go": BUDGET + 1 }, {});
  assert.equal(violations.length, 1);
});

test("a file at exactly the budget passes", () => {
  assert.deepEqual(evaluate({ "a.go": BUDGET }, {}).violations, []);
});

test("a grandfathered file may shrink but never grow", () => {
  const base = { "big.js": 5000 };
  assert.deepEqual(evaluate({ "big.js": 4990 }, base).violations, []);
  assert.deepEqual(evaluate({ "big.js": 5000 }, base).violations, []);
  assert.equal(evaluate({ "big.js": 5001 }, base).violations.length, 1);
});

test("housekeeping: back under budget, or deleted, is a note, not a failure", () => {
  const r = evaluate({ "was-big.swift": 900 }, { "was-big.swift": 1200, "gone.go": 3000 });
  assert.deepEqual(r.violations, []);
  assert.equal(r.notes.length, 2);
});

test("tests get the larger budget", () => {
  assert.equal(budgetFor("db_test.go"), TEST_BUDGET);
  assert.equal(budgetFor("test/crypto.test.mjs"), TEST_BUDGET);
  assert.equal(budgetFor("ios/LChatCore/Tests/LChatCoreTests/X.swift"), TEST_BUDGET);
  assert.equal(budgetFor("ios/LChatMacFeedTests/FeedPerfGateTests.swift"), TEST_BUDGET);
  assert.equal(budgetFor("web/static/shell.js"), BUDGET);
});

test("the repo is within its budgets", () => {
  const sizes = {};
  for (const p of sourceFiles()) sizes[p] = lineCount(p);
  const baseline = JSON.parse(readFileSync(new URL("../tools/size-budget.json", import.meta.url)));
  const { violations } = evaluate(sizes, baseline);
  assert.deepEqual(violations, [], violations.join("\n"));
});
