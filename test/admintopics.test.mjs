// 🤖 Tests for Admin's address and its topics (admintopics.js).
//   node --test test/admintopics.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { TOPICS, topicIn } from "../web/static/admintopics.js";

test("topicIn: not Admin's address is null, the list is empty, a topic is its id", () => {
  for (const other of ["", "#", null, "#administrator", "#thread=admin", "#admin=reports", "#admin/reports/3", "#l=admin/reports"])
    assert.equal(topicIn(other), null, String(other));
  assert.equal(topicIn("#admin"), "");
  assert.equal(topicIn("#admin/"), "");
  for (const { id } of TOPICS) assert.equal(topicIn("#admin/" + id), id);
  assert.equal(topicIn("#admin/people"), "", "a topic this version hasn't got opens the list");
});

// A section without a topic would be in the chat's panel and missing from the
// page, and nobody would notice.
test("every section of the panel belongs to a topic, and every topic has one", () => {
  const used = new Set(), names = [];
  for (const f of ["adminpanel", "adminpanel-joinlinks", "adminpanel-levels", "adminpanel-reports"]) {
    const src = readFileSync(new URL(`../web/static/${f}.js`, import.meta.url), "utf8");
    for (const [, title, , topic] of src.matchAll(/= section\("([^"]+)"(, "([^"]*)")?\)/g)) {
      names.push(title);
      assert.ok(TOPICS.some((t) => t.id === topic), `“${title}” has no topic`);
      used.add(topic);
    }
  }
  assert.deepEqual([...names].sort(), ["Access levels", "Audit log", "Delegate admin role", "Features", "Join links", "Permissions", "Photo", "Privacy", "Reports", "This space", "Updates"]);
  assert.deepEqual(TOPICS.map((t) => t.id).filter((id) => !used.has(id)), []);
});

test("the service worker's banners open topics that exist", () => {
  const sw = readFileSync(new URL("../web/static/sw.js", import.meta.url), "utf8");
  const asked = [...sw.matchAll(/admin: "([^"]+)"/g)].map((m) => m[1]);
  assert.deepEqual(asked, ["reports", "invites"]);
  for (const id of asked) assert.equal(topicIn("#admin/" + id), id);
});
