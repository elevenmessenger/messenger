// 🤖 file-budgets.test.mjs — every source file stays under its line ceiling
// (tools/file-budgets.mjs explains the ratchet), plus the pure rules behind it.
import { test } from "node:test";
import assert from "node:assert";
import { check, tighten, isBudgeted, countLines, currentSizes, loadBudgets } from "../tools/file-budgets.mjs";

test("the repo is within its file budgets", () => {
  const problems = check(currentSizes(), loadBudgets());
  assert.deepStrictEqual(problems, [], "\n" + problems.join("\n") +
    "\n(Move new code into its own module. After a split, `node tools/file-budgets.mjs --tighten`.)");
});

test("every listed budget is over the limit and not above the file's size", () => {
  const sizes = currentSizes();
  for (const [path, budget] of Object.entries(loadBudgets())) {
    assert.ok(budget > 1000, `${path}: budget ${budget} is under the limit; drop it (--tighten)`);
    assert.ok(path in sizes && budget >= sizes[path], `${path}: stale entry; run --tighten`);
  }
});

test("unlisted files must be within the limit", () => {
  assert.deepStrictEqual(check({ "a.js": 1000 }, {}, 1000), []);
  assert.strictEqual(check({ "a.js": 1001 }, {}, 1000).length, 1);
});

test("listed files may shrink but never grow", () => {
  assert.deepStrictEqual(check({ "big.go": 4000 }, { "big.go": 4200 }, 1000), []);
  assert.deepStrictEqual(check({ "big.go": 4200 }, { "big.go": 4200 }, 1000), []);
  assert.strictEqual(check({ "big.go": 4201 }, { "big.go": 4200 }, 1000).length, 1);
});

test("a listed file that no longer exists is flagged", () => {
  assert.strictEqual(check({}, { "gone.js": 2000 }, 1000).length, 1);
});

test("tighten lowers budgets, drops files under the limit, never raises", () => {
  const next = tighten(
    { "shrunk.js": 3000, "small.js": 900, "grew.js": 5000 },
    { "shrunk.js": 3500, "small.js": 1500, "grew.js": 4000, "gone.js": 2000 },
    1000,
  );
  assert.deepStrictEqual(next, { "shrunk.js": 3000, "grew.js": 4000 });
});

test("vendored code, tests and test data are not budgeted", () => {
  for (const p of ["web/static/shell.js", "internal/messenger/db.go", "ios/LChatMac/NativeFeedView.swift", "tools/dev.mjs"]) {
    assert.ok(isBudgeted(p), p);
  }
  for (const p of [
    "web/static/vendor/prosemirror.js", "internal/messenger/db_test.go", "test/ui.test.mjs", "home/test/fx.test.mjs",
    "crypto/testdata/x.go", "ios/LChatCore/Tests/LChatCoreTests/A.swift", "ios/LChatUITests/B.swift",
    "README.md", "web/static/style.css",
  ]) {
    assert.ok(!isBudgeted(p), p);
  }
});

test("lines are counted like wc -l", () => {
  assert.strictEqual(countLines(""), 0);
  assert.strictEqual(countLines("a\nb\n"), 2);
  assert.strictEqual(countLines("a\nb"), 1);
});
