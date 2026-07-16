// 🤖 Pure-helper tests (Node, no DOM) — the Eleven convention of keeping
// decision logic out of DOM code so it can be pinned here.
import test from "node:test";
import assert from "node:assert/strict";
import { relTime, initials, countLabel, inboxSections } from "../web/static/ui.js";

test("inboxSections partitions like Jelly's Inbox model", () => {
  const me = 7;
  const conversations = [
    { id: 1, assignee_ids: [], ignored_by_me: false },   // brand new
    { id: 2, assignee_ids: [7], ignored_by_me: false },  // mine
    { id: 3, assignee_ids: [], ignored_by_me: true },    // unassigned (ignored)
    { id: 4, assignee_ids: [9], ignored_by_me: false },  // someone else's
    { id: 5, assignee_ids: [7, 9], ignored_by_me: true } // mine wins over ignore
  ];
  const s = inboxSections(conversations, me);
  assert.deepEqual(s.brand_new.map((c) => c.id), [1]);
  assert.deepEqual(s.yours.map((c) => c.id), [2, 5]);
  assert.deepEqual(s.unclaimed.map((c) => c.id), [3]);
  assert.deepEqual(s.not_yours.map((c) => c.id), [4]);
});

test("relTime buckets", () => {
  const now = Date.parse("2026-07-16T12:00:00Z");
  assert.equal(relTime(now - 30_000, now), "now");
  assert.equal(relTime(now - 5 * 60_000, now), "5m");
  assert.equal(relTime(now - 3 * 3_600_000, now), "3h");
  assert.equal(relTime(now - 2 * 86_400_000, now), "2d");
});

test("initials from names and addresses", () => {
  assert.equal(initials("Sarah Chen", ""), "SC");
  assert.equal(initials("", "mike@acmetools.test"), "MI");
  assert.equal(initials("Cher", ""), "CH");
  assert.equal(initials("", ""), "?");
});

test("countLabel pluralises and localises", () => {
  assert.equal(countLabel(1, "conversation"), "1 conversation");
  assert.equal(countLabel(2, "conversation"), "2 conversations");
  assert.ok(countLabel(2723, "message").startsWith((2723).toLocaleString()));
});
