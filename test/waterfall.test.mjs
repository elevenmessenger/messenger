// Tests for the funding waterfall (docs/funding.md).  node test/waterfall.test.mjs
// The pinned vectors in test/waterfall-vectors.json are the spec: a failure
// means the implementation drifted from docs/funding.md, and the fix is the
// code (or a deliberate new algorithm version), never the vector.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { waterfall, applyQuarter, splitSurplus, monthsBetween, SPLIT } from "../tools/waterfall.mjs";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.message));
    failures++;
  }
}

const { vectors } = JSON.parse(readFileSync(new URL("./waterfall-vectors.json", import.meta.url), "utf8"));

for (const v of vectors) {
  await test("vector: " + v.name, () => {
    const result = waterfall(v.ledger, v.quarter);
    for (const [key, want] of Object.entries(v.expected)) {
      assert.deepEqual(result[key], want, key);
    }
  });
}

// Every distributed cent must be accounted for — nothing leaks, nothing is
// minted. This holds for every vector, not just the hand-picked ones.
await test("conservation: pools sum to D; investor pool = payments + retained + residue", () => {
  for (const v of vectors) {
    const r = waterfall(v.ledger, v.quarter);
    if (!r.distributed) {
      assert.equal(r.payments.length, 0, v.name);
      continue;
    }
    assert.equal(r.investorPool + r.teamPool + r.commonsPool, r.distributable, v.name);
    const paid = r.payments.reduce((s, p) => s + p.amount, 0);
    assert.equal(paid + r.retained + r.residue, r.investorPool, v.name);
  }
});

await test("determinism: identical inputs produce identical outputs", () => {
  for (const v of vectors) {
    assert.deepEqual(waterfall(v.ledger, v.quarter), waterfall(v.ledger, v.quarter), v.name);
  }
});

await test("waterfall never mutates the ledger it is given", () => {
  const v = vectors[0];
  const before = JSON.stringify(v.ledger);
  waterfall(v.ledger, v.quarter);
  assert.equal(JSON.stringify(v.ledger), before);
});

await test("applyQuarter folds the result back into a publishable ledger", () => {
  const v = vectors[0]; // the doc's worked example
  const { result, ledger } = applyQuarter(v.ledger, v.quarter);
  assert.deepEqual(
    ledger.notes.map((n) => ({ id: n.id, remainingCap: n.remainingCap })),
    result.notes,
  );
  const q = ledger.quarters.at(-1);
  assert.equal(q.id, v.quarter.id);
  assert.equal(q.floorMet, true);
  assert.deepEqual(q.payments, result.payments);
  // The fold keeps everything an auditor needs to re-run the quarter.
  assert.equal(q.revenue, v.quarter.revenue);
  assert.equal(q.investorPool, result.investorPool);
});

await test("splitSurplus: shares match SPLIT and rounding favours the commons", () => {
  assert.deepEqual(SPLIT, { investors: 60, team: 25, commons: 15 });
  for (const D of [1, 2, 3, 99, 100, 10001, 800000]) {
    const { investors, team, commons } = splitSurplus(D);
    assert.equal(investors + team + commons, D, "D=" + D);
    assert.ok(commons >= Math.floor((D * SPLIT.commons) / 100), "D=" + D);
  }
});

await test("monthsBetween counts whole calendar months", () => {
  assert.equal(monthsBetween("2026-09-30", "2028-09-29"), 23);
  assert.equal(monthsBetween("2026-09-30", "2028-09-30"), 24);
  assert.equal(monthsBetween("2026-09-30", "2028-12-31"), 27);
  assert.equal(monthsBetween("2026-01-31", "2026-02-28"), 0);
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
