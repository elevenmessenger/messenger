// 🤖 Tests for Admin's address and its topics (admintopics.js).
//   node --test test/admintopics.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { TOPICS, placeIn } from "../web/static/admintopics.js";

test("placeIn: null when it isn't Admin's address, or else a topic, and whose page or which report", () => {
  for (const other of ["", "#", null, "#administrator", "#thread=admin", "#admin=reports", "#admin/profile/3", "#admin/reports/", "#admin/apps/", "#admin/apps/app-a/b", "#admin/reports/a/b", "#admin/people/", "#admin/people/a/b", "#admin/people/a%20b", "#l=admin/reports"])
    assert.equal(placeIn(other), null, String(other));
  const on = (topic, id = "") => ({ topic, id });
  assert.deepEqual(placeIn("#admin"), on(""));
  assert.deepEqual(placeIn("#admin/"), on(""));
  for (const { id } of TOPICS) assert.deepEqual(placeIn("#admin/" + id), on(id));
  assert.deepEqual(placeIn("#admin/people/u_1-aB"), on("people", "u_1-aB"));
  assert.deepEqual(placeIn("#admin/reports/r_1-aB"), on("reports", "r_1-aB"));
  assert.deepEqual(placeIn("#admin/invites/asking"), on("invites", "asking"));
  assert.deepEqual(placeIn("#admin/reports/log"), on("reports", "log"));
  assert.deepEqual(placeIn("#admin/server/repair"), on("server", "repair"));
  assert.deepEqual(placeIn("#admin/apps/bot-u_1-aB"), on("apps", "bot-u_1-aB"));
  assert.deepEqual(placeIn("#admin/levels/members-t_1-aB"), on("levels", "members-t_1-aB"));
  assert.deepEqual(placeIn("#admin/later"), on(""), "a topic this version hasn't got opens Overview");
});

// A section without a topic would be in the chat's panel and missing from the
// page, and nobody would notice.
test("every section of the panel belongs to a topic, and every topic but the first two has one", () => {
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
  assert.deepEqual(TOPICS.map((t) => t.id).filter((id) => !used.has(id)), ["", "people"], "pages of their own");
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
  for (const id of asked) assert.equal(placeIn("#admin/" + id).topic, id);
});
