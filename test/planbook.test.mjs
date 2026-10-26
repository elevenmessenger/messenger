// 🤖 Eleven's closing plans beat: the price lines come from the live price
// book, localise their numbers, and pluralise their counts. The Swift twin
// (ios/LChatCore/Tests/LChatCoreTests/PlanBookTests.swift) pins the same
// en-IE cases, so web and native say the same thing.
import assert from "node:assert/strict";
import { test } from "node:test";
import { formatStorage, formatEuros, planPriceText, planStorageText, planLine, planBeat, plansPageURL } from "../web/static/planbook.js";

// The book as production serves it (docs/tier-economics.md § The price book),
// plus the storage allowances the provisioner now publishes beside it.
const BOOK = {
  tiers: [
    { key: "family", name: "Family", label: "€5.50/year", eur: 5.5, storage_bytes: 5e9 },
    { key: "community", name: "Community & Friends", label: "€0.11/member/year", eur: 0.11, per_seat: true, min_seats: 100, storage_bytes: 20e9 },
    { key: "business", name: "Business", label: "€11/person/year", eur: 11, per_seat: true, business: true, storage_bytes_per_seat: 11e9 },
  ],
  free_storage_bytes: 1e9,
};

await test("planbook: stickers drop .00 but keep real cents", () => {
  assert.equal(formatEuros(5.5, "en-IE"), "€5.50");
  assert.equal(formatEuros(11, "en-IE"), "€11");
  assert.equal(formatEuros(0.11, "en-IE"), "€0.11");
  // Localised, not hand-built: a German reader gets a German sticker.
  assert.equal(formatEuros(5.5, "de-DE").replace(/\s/g, " "), "5,50 €");
});

await test("planbook: storage reads in decimal units, localised", () => {
  assert.equal(formatStorage(1e9, "en-IE"), "1 GB");
  assert.equal(formatStorage(11e9, "en-IE"), "11 GB");
  assert.equal(formatStorage(1.5e12, "en-IE"), "1.5 TB");
  assert.equal(formatStorage(1.5e12, "de-DE"), "1,5 TB");
  assert.equal(formatStorage(500e6, "en-IE"), "500 MB");
  assert.equal(formatStorage(0, "en-IE"), "");
  assert.equal(formatStorage(undefined, "en-IE"), "");
});

await test("planbook: each tier's price, said plainly", () => {
  const [fam, com, biz] = BOOK.tiers;
  assert.equal(planPriceText(fam, "en-IE"), "€5.50 a year");
  assert.equal(planPriceText(com, "en-IE"), "€0.11 per member a year (€11 minimum, covering the first 100 members)");
  assert.equal(planPriceText(biz, "en-IE"), "€11 per person a year, excl. VAT");
  // The floor's count localises: 1,000 not 1000.
  assert.match(planPriceText({ ...com, min_seats: 1000 }, "en-IE"), /covering the first 1,000 members/);
  // No numeric sticker → the operator's label, verbatim (never a guess).
  assert.equal(planPriceText({ name: "Legacy", label: "€4/month" }, "en-IE"), "€4/month");
});

await test("planbook: storage per tier, flat or per person", () => {
  const [fam, com, biz] = BOOK.tiers;
  assert.equal(planStorageText(fam, "en-IE"), "5 GB of storage");
  assert.equal(planStorageText(com, "en-IE"), "20 GB of storage");
  assert.equal(planStorageText(biz, "en-IE"), "11 GB of storage per person");
  assert.equal(planStorageText({ name: "X", eur: 1 }, "en-IE"), "", "caps unpublished → say nothing");
});

await test("planbook: the beat's list + free allowance from one book", () => {
  const beat = planBeat(BOOK, "en-IE");
  assert.equal(
    beat.list,
    "• Family: €5.50 a year · 5 GB of storage\n" +
      "• Community & Friends: €0.11 per member a year (€11 minimum, covering the first 100 members) · 20 GB of storage\n" +
      "• Business: €11 per person a year, excl. VAT · 11 GB of storage per person",
  );
  assert.equal(beat.freeStorage, "1 GB");
  // An empty or missing book: nothing to talk through, nothing invented.
  assert.deepEqual(planBeat({ tiers: [] }, "en-IE"), { list: "", freeStorage: "" });
  assert.deepEqual(planBeat(null, "en-IE"), { list: "", freeStorage: "" });
  // A tier the book can't describe is dropped, not rendered half-empty.
  assert.equal(planLine({ key: "x", eur: 3 }, "en-IE"), null);
});

await test("planbook: the plans page is home's upgrade link for this space", () => {
  assert.equal(plansPageURL("https://home.example.com", "abc.11ch.at"), "https://home.example.com/#upgrade=abc.11ch.at");
  assert.equal(plansPageURL("https://home.example.com/", "abc.11ch.at"), "https://home.example.com/#upgrade=abc.11ch.at");
  assert.equal(plansPageURL("", "abc.11ch.at"), "");
});
