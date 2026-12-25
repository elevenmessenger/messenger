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

// One that's missing here could still fail inside the import, and in some
// browsers that can't be put right without a reload (adminway.js).
test("the page's parts are all the files the chats don't load first", () => {
  const root = new URL("../web", import.meta.url).href;
  const load = (path, into) => {
    if (into.has(path)) return into;
    into.add(path);
    const src = readFileSync(new URL(root + path), "utf8");
    for (const m of src.matchAll(/^(?:import|export)\b[^;"=]*?(?:from\s*)?"([^"]+\.js)"/gm))
      load(m[1].startsWith("/") ? m[1] : new URL(root + path + "/../" + m[1]).href.slice(root.length), into);
    return into;
  };
  const chats = load("/static/shell.js", new Set());
  assert.ok(chats.has("/static/adminway.js") && chats.size > 50, "found what the chats load");
  const parts = [...load("/static/adminpage.js", new Set())].filter((path) => !chats.has(path)).map((path) => path.slice(8, -3));
  const listed = JSON.parse(/PARTS = (\[[^\]]*\])/.exec(readFileSync(new URL("../web/static/adminway.js", import.meta.url), "utf8"))[1]);
  assert.deepEqual([...listed].sort(), parts.sort());
});

test("the service worker's banners open topics that exist", () => {
  const sw = readFileSync(new URL("../web/static/sw.js", import.meta.url), "utf8");
  const asked = [...sw.matchAll(/admin: "([^"]+)"/g)].map((m) => m[1]);
  assert.deepEqual(asked, ["reports", "invites"]);
  for (const id of asked) assert.equal(topicIn("#admin/" + id), id);
});
