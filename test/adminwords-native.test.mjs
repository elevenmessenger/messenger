// 🤖 The iPhone and Mac Admin say what the web's does. Every piece of text in
// AdminWords.swift, between its BEGIN and END, has to be in the web's words too.
// The parts that change (a name, a number) are cut out on both sides first.
//   node --test test/adminwords-native.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL("../" + path, import.meta.url), "utf8");
const web = ["adminwords", "admintopics", "adminpage", "adminpeoplepage", "adminask", "peoplebridge", "adminway"].map((f) => read(`web/static/${f}.js`)).join("\n");

// The fixed parts of each "…" in Swift, without the comments.
function pieces(swift) {
  const code = swift.split("\n").map((l) => l.replace(/^\s*\/\/.*$/, "")).join("\n");
  const out = [];
  for (const [, text] of code.matchAll(/"((?:\\\((?:[^()]|\([^()]*\))*\)|[^"\\])*)"/g)) {
    for (const part of text.split(/\\\((?:[^()]|\([^()]*\))*\)/)) if (/[A-Za-z]/.test(part)) out.push(part.trim());
  }
  return out;
}

test("every word in AdminWords.swift is the web's", () => {
  const src = read("ios/LChatCore/Sources/LChatCore/AdminWords.swift");
  const begin = src.indexOf("// BEGIN ADMIN_WORDS"), end = src.indexOf("// END ADMIN_WORDS");
  assert.ok(begin > 0 && end > begin, "AdminWords.swift must keep its BEGIN and END");
  const topics = [...src.matchAll(/case \.\w+: "([A-Z][^"]*)"/g)].map((m) => m[1]);
  assert.equal(topics.length, 7);
  const found = [...pieces(src.slice(begin, end)), ...topics];
  assert.ok(found.length > 50, "found only " + found.length);
  assert.deepEqual(found.filter((p) => !web.includes(p)), []);
});

test("the check notices a changed word", () => {
  assert.deepEqual(pieces('static func made(_ who: String) -> String { "\\(who) is an admin now." }'), ["is an admin now."]);
  assert.deepEqual(pieces('"About \\(first) and \\((n - 1).formatted()) others"'), ["About", "and", "others"]);
  assert.ok(!web.includes("They could not be removed."));
});
