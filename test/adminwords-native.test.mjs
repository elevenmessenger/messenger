// 🤖 The iPhone and Mac Admin say what the web's does. Every piece of text in
// AdminWords.swift and the others like it, between BEGIN and END, has to be in the web's words too.
// The parts that change (a name, a number) are cut out on both sides first.
//   node --test test/adminwords-native.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL("../" + path, import.meta.url), "utf8");
const web = ["adminwords", "admintopics", "adminpage", "adminpeoplepage", "adminask", "peoplebridge", "adminway", "adminreportwords", "adminreportspage", "adminlinkwords", "adminlinkspage", "knock", "adminspacewords", "adminprofilepage", "adminserverpage"].map((f) => read(`web/static/${f}.js`)).join("\n");

// The fixed parts of each "…" in Swift, without the comments.
function pieces(swift) {
  const code = swift.split("\n").map((l) => l.replace(/^\s*\/\/.*$/, "")).join("\n");
  const out = [];
  for (const [, text] of code.matchAll(/"((?:\\\((?:[^()]|\([^()]*\))*\)|[^"\\])*)"/g)) {
    for (const part of text.split(/\\\((?:[^()]|\([^()]*\))*\)/)) if (/[A-Za-z]/.test(part)) out.push(part.trim());
  }
  return out;
}

const words = (file) => {
  const src = read(`ios/LChatCore/Sources/LChatCore/${file}.swift`);
  const begin = src.indexOf("// BEGIN ADMIN_WORDS"), end = src.indexOf("// END ADMIN_WORDS");
  assert.ok(begin > 0 && end > begin, file + ".swift must keep its BEGIN and END");
  return { src, found: pieces(src.slice(begin, end)) };
};

test("every word in AdminWords.swift is the web's", () => {
  const { src, found } = words("AdminWords");
  const topics = [...src.matchAll(/case \.\w+: "([A-Z][^"]*)"/g)].map((m) => m[1]);
  assert.equal(topics.length, 7);
  assert.ok(found.length > 50, "found only " + found.length);
  assert.deepEqual([...found, ...topics].filter((p) => !web.includes(p)), []);
});

test("and in AdminReportWords.swift", () => {
  const { found } = words("AdminReportWords");
  assert.ok(found.length > 60, "found only " + found.length);
  assert.deepEqual(found.filter((p) => !web.includes(p)), []);
});

test("and in AdminLinkWords.swift", () => {
  const { found } = words("AdminLinkWords");
  assert.ok(found.length > 70, "found only " + found.length);
  assert.deepEqual(found.filter((p) => !web.includes(p)), []);
});

test("and in AdminSpaceWords.swift", () => {
  const { found } = words("AdminSpaceWords");
  assert.ok(found.length > 55, "found only " + found.length);
  assert.deepEqual(found.filter((p) => !web.includes(p)), []);
});

// The web's half of these is in a change of its own, and may land after this.
const apps = ["adminappswords", "adminappspage", "adminbotspage", "aimodels"].map((f) => `web/static/${f}.js`);
const here = apps.every((f) => existsSync(new URL("../" + f, import.meta.url)));
test("and in AdminAppWords.swift", { skip: !here && "the web's Apps and bots pages aren't here yet" }, () => {
  const all = web + apps.map(read).join("\n"), { found } = words("AdminAppWords");
  assert.ok(found.length > 65, "found only " + found.length);
  assert.deepEqual(found.filter((p) => !all.includes(p)), []);
});

const levels = ["adminlevelwords", "adminlevelspage"].map((f) => `web/static/${f}.js`);
const levelsHere = levels.every((f) => existsSync(new URL("../" + f, import.meta.url)));
test("and in AdminLevelWords.swift", { skip: !levelsHere && "the web's Access levels pages aren't here yet" }, () => {
  const all = web + levels.map(read).join("\n"), { found } = words("AdminLevelWords");
  assert.ok(found.length > 65, "found only " + found.length);
  assert.deepEqual(found.filter((p) => !all.includes(p)), []);
});

test("the check notices a changed word", () => {
  assert.deepEqual(pieces('static func made(_ who: String) -> String { "\\(who) is an admin now." }'), ["is an admin now."]);
  assert.deepEqual(pieces('"About \\(first) and \\((n - 1).formatted()) others"'), ["About", "and", "others"]);
  assert.ok(!web.includes("They could not be removed."));
});
