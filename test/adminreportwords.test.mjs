// 🤖 Tests for the words on Admin's Reports pages (adminreportwords.js).
//   node --test test/adminreportwords.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as R from "../web/static/adminreportwords.js";

const NOW = new Date(2026, 11, 25, 15, 0).getTime();
const at = (day, hour, min) => new Date(2026, 11, day, hour, min).getTime() / 1000;
const clock = (ts) => new Date(ts * 1000).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });

test("who a report is about, and why", () => {
  const t = (category) => R.titleOf({ reported_name: "Finn", content: category && { category } });
  assert.equal(t("spam"), "Finn: spam");
  assert.equal(t("other"), "Finn: something else");
  assert.equal(t(null), "Finn", "one that can't be read");
  assert.equal(t("constructor"), "Finn", "only the reasons we know");
});

test("who sent it, where and when", () => {
  const rep = { reporter_name: "Dara", group_name: "Rehearsals", created_at: at(25, 14, 10) };
  assert.equal(R.fromLine(rep, NOW), `From Dara, in Rehearsals. Today, ${clock(rep.created_at)}`);
  assert.equal(R.fromLine({ ...rep, group_name: "", created_at: at(24, 9, 5) }, NOW), `From Dara. Yesterday, ${clock(at(24, 9, 5))}`);
  assert.match(R.fromLine({ ...rep, reporter_name: "A former member" }, NOW), /^From a former member, in /);
  assert.match(R.timeOf(at(2, 11, 40), NOW), /December|2/);
  assert.equal(R.often("Dara", 4), "Dara has sent 4 reports");
  assert.equal(R.said("A former member"), "What a former member said");
  assert.equal(R.messages(1), "The message");
  assert.equal(R.messages(3), "The messages");
});

test("the count on the tab", () => {
  assert.equal(R.openTab(2), "Open, 2");
  assert.equal(R.openTab(0), "Open");
  assert.equal(R.openTab(1200), "Open, " + (1200).toLocaleString());
});

test("every way the server can close a report says what was done", () => {
  const src = readFileSync(new URL("../internal/messenger/server.go", import.meta.url), "utf8");
  const [, actions] = /case ("dismissed"[^:]*):/.exec(src);
  for (const [, action] of actions.matchAll(/"(\w+)"/g))
    assert.match(R.closedLine({ action, resolved_name: "Aoife" }), /^Closed by Aoife\. [A-Z].+\.$/, action);
  assert.equal(R.closedLine({ action: "warned", resolved_name: "Aoife" }), "Closed by Aoife. A warning was sent.");
  assert.equal(R.closedLine({ action: "later", resolved_name: "" }), "Closed by an admin.");
});

test("what admins have done reads as a sentence", () => {
  const e = (action, more) => R.deedLine({ actor_id: "a", actor_name: "Aoife", subject_id: "f", subject_name: "Finn", action, ...more });
  assert.equal(e("join.auto", { actor_id: "auto", actor_name: "someone", subject_name: "Ben" }), "Ben came in from a join link");
  assert.equal(e("joinlink.approval.auto", { subject_name: "" }), "Aoife set a join link to let anyone in");
  assert.equal(e("joinlink.approval.manual", { subject_name: "" }), "Aoife set a join link so an admin lets each person in");
  assert.equal(e("member.warned"), "Aoife warned Finn");
  assert.equal(e("join.approved", { subject_name: "$& Co" }), "Aoife let $& Co in from a join link");
  assert.equal(e("report.resolved", { detail: "dismissed" }), "Aoife closed a report. Nothing was needed.");
  assert.equal(e("report.resolved", { detail: "" }), "Aoife closed a report");
  assert.equal(e("admin.removed", { subject_id: "a" }), "Aoife stopped being an admin");
});

// The chat's own panel still says these itself (adminpanel-reports.js). It says
// "resolved" where this says "closed", like the button here.
test("the panel in Admin's chat knows the same deeds", () => {
  const src = readFileSync(new URL("../web/static/adminpanel-reports.js", import.meta.url), "utf8");
  const there = Object.fromEntries([.../AUD_VERBS = \{([^}]*)\}/.exec(src)[1].matchAll(/"([^"]+)": "([^"]+)"/g)].map((m) => [m[1], m[2]]));
  assert.deepEqual({ ...there, "report.resolved": "closed a report" }, R.DEEDS);
});
