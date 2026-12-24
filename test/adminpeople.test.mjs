// 🤖 Who the console counts as a member, and who it offers to resend or cancel.
import { test } from "node:test";
import assert from "node:assert/strict";
import { peopleSummary } from "../web/static/adminpeople.js";

const person = (id, joined, devices) => ({ id, joined, devices });

test("a member who signed out everywhere is counted, never offered as an invite", () => {
  const s = peopleSummary([person("here", true, 1), person("away", true, 0), person("invited", false, 0)]);
  assert.equal(s.text, "2 members, 1 not signed in on any device");
  assert.deepEqual(s.rows.map((u) => u.id), ["invited"]);
});

test("the only member signing out doesn't bring back “invite the first person”", () => {
  const s = peopleSummary([person("away", true, 0)]);
  assert.equal(s.anyJoined, true);
  assert.equal(s.text, "1 member, 1 not signed in on any device");
});

test("everyone signed in, and bots, read as before", () => {
  const bot = { id: "bot", joined: true, devices: 1, is_agent: true };
  const s = peopleSummary([person("a", true, 2), bot]);
  assert.equal(s.text, "1 member");
  assert.deepEqual(s.rows.map((u) => u.id), ["bot"]);
  assert.equal(peopleSummary([person("x", false, 0)]).anyJoined, false);
});
