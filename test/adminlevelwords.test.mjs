// 🤖 Tests for the words on Admin's Access levels pages (adminlevelwords.js).
//   node --test test/adminlevelwords.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import * as W from "../web/static/adminlevelwords.js";

test("what a level costs", () => {
  const line = (price_cents, currency, interval) => W.priceLine({ price_cents, currency, interval }).replace(/\u00a0/g, " ");
  assert.equal(line(0), "Not for sale");
  assert.match(line(500, "eur", "month"), /^€5 a month$|^5 € a month$/);
  assert.match(line(750, "gbp", "year"), /^£7\.50 a year$/);
  assert.match(line(123400, "usd", "month"), /^\$1,234 a month$|^US\$1,234 a month$/);
  assert.match(line(1100, "eur", "once"), /^€11 once$/);
});

test("an amount that's been typed", () => {
  for (const [typed, cents] of [["5", 500], [" 7.50 ", 750], ["7,5", 750], ["0.99", 99], ["100000", 10000000], ["100000.01", 0], ["0", 0], ["", 0], ["-5", 0], ["5.505", 0], ["1,000", 0], ["1e3", 0], ["five", 0]])
    assert.equal(W.centsIn(typed), cents, typed);
  for (const cents of [500, 750, 99, 10000000]) assert.equal(W.centsIn(W.amountOf(cents)), cents, "what it's shown as can be saved again");
  assert.equal(W.amountOf(0), "");
});

test("paying once is only offered to a level that's sold that way already", () => {
  assert.deepEqual(W.billed("month").map(([v]) => v), ["month", "year"]);
  assert.deepEqual(W.billed("once").map(([v]) => v), ["month", "year", "once"]);
});

test("what's asked before somebody is taken out", () => {
  assert.equal(W.takeOut("Aoife", { only: false, paid: false }), "");
  assert.equal(W.takeOut("Aoife", { only: true, paid: false }), "Remove Aoife from this level? Nobody else has the key to it yet, so it could never be used again.");
  assert.equal(W.takeOut("Aoife", { only: false, paid: true }), "Remove Aoife from this level? Any monthly or yearly payment they make for it stops straight away. Nothing is refunded automatically.");
  assert.ok(W.paidFor({ price_cents: 500 }) && W.paidFor({ price_cents: 0, paying: ["a"] }), "for sale, or not any more but still paid for");
  assert.ok(!W.paidFor({ price_cents: 0 }) && !W.paidFor({ price_cents: 0, paying: [] }));
  assert.match(W.takeOut("Aoife", { only: true, paid: true }), /never be used again\. Any monthly or yearly payment/);
});

test("counts", () => {
  assert.equal(W.waiting(1), "1 person is waiting for their key to this level. They’ll get it when someone who has it opens Eleven on the web.");
  assert.equal(W.waiting(1200), "1,200 people are waiting for their keys to this level. They’ll get them when someone who has one opens Eleven on the web.");
});

test("where the pages are: a level is never taken for one of the others", () => {
  assert.deepEqual(W.readAt(W.levelAt("new")), { page: "level", id: "new" });
  assert.deepEqual(W.readAt(W.membersAt("a-b_c")), { page: "members", id: "a-b_c" });
  assert.deepEqual(W.readAt(W.priceAt("level-1")), { page: "price", id: "level-1" });
  for (const other of [W.NEW_AT, W.DONATIONS_AT, W.CONTRIBUTE_AT, "level-", "3"]) assert.equal(W.readAt(other), null, other);
});
