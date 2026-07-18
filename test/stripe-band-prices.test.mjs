// Tests for the band-price minting tool's pure parts — the committed table
// must stay the doc's matrix.  node test/stripe-band-prices.test.mjs
import assert from "node:assert/strict";
import { BAND_TABLE, priceLabel, netEURYear } from "../tools/stripe-band-prices.mjs";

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

await test("the table is the doc's charm-rounded matrix — 19 prices in all", () => {
  // 5 base + 14 band prices: nominally 5 × 4, minus friends monthly's
  // solidarity — deliberately absent (Stripe's fixed fee makes ~€1/month
  // fee-hostile; annual matches how those buyers think about €10).
  const tiers = Object.keys(BAND_TABLE);
  assert.equal(tiers.length, 5);
  const bandCount = tiers.reduce((n, t) => n + Object.keys(BAND_TABLE[t].bands).length, 0);
  assert.equal(tiers.length + bandCount, 19);
  assert.ok(!BAND_TABLE.friends.bands.solidarity, "friends monthly must not offer solidarity");
  // Spot-pin the doc's boldest figures.
  assert.equal(BAND_TABLE.family.bands.supporter, 700);
  assert.equal(BAND_TABLE.family.bands.solidarity, 125);
  assert.equal(BAND_TABLE["business-year"].bands.supporter, 139900);
  assert.equal(BAND_TABLE["business-year"].bands.reduced, 49900);
  // Bands only ever use the fixed vocabulary.
  for (const t of tiers) {
    for (const b of Object.keys(BAND_TABLE[t].bands)) {
      assert.ok(["supporter", "reduced", "solidarity"].includes(b), `${t}: unknown band ${b}`);
    }
    assert.ok(["month", "year"].includes(BAND_TABLE[t].interval));
  }
});

await test("priceLabel: whole euros bare, cents as a pair, thousands delimited", () => {
  assert.equal(priceLabel(500, "year"), "€5/year");
  assert.equal(priceLabel(550, "month"), "€5.50/month");
  assert.equal(priceLabel(250, "year"), "€2.50/year");
  assert.equal(priceLabel(139900, "year"), "€1,399/year");
});

await test("netEURYear: the EEA fee model, per charge", () => {
  // Annual: one charge — €5 → 5 − 0.075 − 0.25 = 4.68 (the doc's own figure).
  assert.equal(netEURYear(500, "year"), 4.68);
  // Monthly: twelve charges — €4/m → 48 − 0.72 − 3.00 = 44.28.
  assert.equal(netEURYear(400, "month"), 44.28);
  // The fixed fee visibly bites the small annual prices (why solidarity is annual-only).
  assert.equal(netEURYear(125, "year"), 0.98);
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
