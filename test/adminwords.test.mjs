// 🤖 Tests for the words on Admin's Overview and People (adminwords.js): one of
// something, more than one, and names.
//   node --test test/adminwords.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import * as W from "../web/static/adminwords.js";

const NOW = new Date(2026, 11, 25, 9, 0).getTime();
const ago = (days, hour = 12) => new Date(2026, 11, 25 - days, hour, 0).getTime() / 1000;

test("counts", () => {
  assert.equal(W.reportCount(1), "1 report");
  assert.equal(W.reportCount(1200), `${(1200).toLocaleString()} reports`);
  assert.equal(W.askingCount(1), "1 person asking to join");
  assert.equal(W.askingCount(2), "2 people asking to join");
  assert.equal(W.namedIn(1), "Named in 1 report");
});

test("aboutWho counts people, not reports or names", () => {
  const p = (id, name) => ({ id, name });
  assert.equal(W.aboutWho([]), "");
  assert.equal(W.aboutWho([p("a", "Finn"), p("a", "Finn")]), "About Finn");
  assert.equal(W.aboutWho([p("a", "Finn"), p("b", "Dara")]), "About Finn and Dara");
  assert.equal(W.aboutWho([p("a", "Finn"), p("b", "Finn"), p("c", "Dara")]), "About Finn and 2 others");
});

test("what they pay is only mentioned when they do", () => {
  const levels = [{ id: "a", paying: ["finn"] }, { id: "b" }];
  assert.ok(W.paying(levels, "finn"));
  assert.ok(!W.paying(levels, "dara") && !W.paying(null, "finn"));
  const said = "Their payments for access levels stop straight away. Nothing is refunded automatically. This can’t be undone.";
  for (const ask of [W.ASK.remove, W.ASK.ban]) {
    assert.ok(ask("Finn", true).body.endsWith(". " + said));
    assert.ok(!/pay|refund/.test(ask("Finn", false).body));
    assert.equal(ask("Finn", true).body.replace("Their payments for access levels stop straight away. Nothing is refunded automatically. ", ""), ask("Finn").body);
  }
});

test("how long ago goes by the calendar", () => {
  assert.equal(W.invitedAgo(ago(0, 8), NOW), "Invited today");
  assert.equal(W.invitedAgo(ago(1, 23), NOW), "Invited yesterday");
  assert.equal(W.invitedAgo(ago(3), NOW), "Invited 3 days ago");
  assert.equal(W.invitedAgo(ago(-1), NOW), "Invited today", "a clock that's a little ahead");
  assert.equal(W.notJoined(ago(3), NOW), "Invited 3 days ago. Hasn’t joined yet.");
  assert.equal(W.waitingLine({ created_at: ago(3) }, NOW), "Invited 3 days ago. Hasn’t joined yet.");
  assert.equal(W.waitingLine({ created_at: ago(0, 8), joins_as_admin: true }, NOW), "Invited today. Hasn’t joined yet. They’ll be an admin when they join.");
});

test("how someone came, and when", () => {
  assert.equal(W.cameBy({ joined_via: "Newsletter" }), "Newsletter link");
  assert.equal(W.cameBy({ joined_via: "Our website link" }), "Our website link");
  assert.equal(W.cameBy({ invitedByName: "Ben" }), "Invited by Ben");
  assert.equal(W.cameBy({}), "");
  assert.equal(W.joinedLine({ invitedByName: "Ben", joined_at: ago(1) }, NOW), "Invited by Ben, yesterday");
  assert.equal(W.joinedLine({ joined_at: ago(0) }, NOW), "Today");
  assert.match(W.joinedLine({ joined_via: "Newsletter", joined_at: ago(2) }, NOW), /^Newsletter link, \S+$/);
  assert.ok(!W.joinedLine({ joined_at: ago(20) }, NOW).includes("2026"), "the year only when it isn't this one");
  assert.ok(W.joinedLine({ joined_at: ago(400) }, NOW).includes("2025"));
});
