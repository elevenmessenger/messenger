// 🤖 Tests for the words on Admin's Invites and links pages (adminlinkwords.js).
//   node --test test/adminlinkwords.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import * as L from "../web/static/adminlinkwords.js";

const NOW = new Date(2026, 11, 25, 15, 0).getTime();
const at = (day, hour = 12) => new Date(2026, 11, day, hour).getTime() / 1000;
const long = (y, m, d, year) => new Date(y, m, d).toLocaleDateString([], { day: "numeric", month: "long", ...(year && { year: "numeric" }) });

test("why a link isn't letting anyone in", () => {
  assert.equal(L.stateOf({ joins: 3 }, NOW), "");
  assert.equal(L.stateOf({ joins: 3, paused: true, expires_at: at(20) }, NOW), "Paused");
  assert.equal(L.stateOf({ joins: 3, expires_at: at(20) }, NOW), "Expired");
  assert.equal(L.stateOf({ joins: 3, expires_at: at(26) }, NOW), "");
  assert.equal(L.stateOf({ joins: 50, max_joins: 50 }, NOW), "Full");
});

test("a link in one line, and a request", () => {
  assert.equal(L.linkLine({ approval: "manual", joins: 12, max_joins: 50 }), "You let each person in. 12 of 50 joins used");
  assert.equal(L.linkLine({ approval: "auto", joins: 1 }), "Anyone with the link. 1 join");
  assert.equal(L.askedLine({ link_label: "Newsletter", created_at: at(25, 9) }, NOW), "Newsletter link, today");
  assert.equal(L.askedLine({ link_label: "", created_at: at(24) }, NOW), "Via a join link, yesterday");
});

test("how many people: what the link has now is always there", () => {
  const words = (n) => L.manyChoices(n).map(([, w]) => w);
  assert.deepEqual(words(0), ["Up to 10", "Up to 50", "Up to 100", "No limit"]);
  assert.deepEqual(words(25), ["Up to 10", "Up to 25", "Up to 50", "Up to 100", "No limit"]);
});

test("when it stops: a date, at the end of that day", () => {
  assert.deepEqual(L.stopsChoices(0, NOW).map(([, w]) => w), [long(2026, 11, 26), long(2027, 0, 1, true), long(2027, 0, 24, true), "Never"]);
  const [ts] = L.stopsChoices(0, NOW)[0];
  assert.equal(new Date(ts * 1000).toString().includes("23:59:59"), true);
  const own = at(29);
  assert.deepEqual(L.stopsChoices(own, NOW).map(([v]) => v).indexOf(own), 1, "its own date, in order");
  assert.equal(L.stopsChoices(ts, NOW).length, 4, "not twice");
});
