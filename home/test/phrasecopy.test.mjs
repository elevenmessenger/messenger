// 🤖 Phrase sign-in copy drift gate: the native apps carry the signed-off
// strings in ios/LChatCore/Sources/LChatCore/PhraseCopy.swift; this reads
// that table with a line regex (one `"id": "text",` per line between the
// BEGIN/END markers — no Swift parser needed) and requires it to equal
// home/web/static/phrasecopy.js's PHRASE_COPY exactly: same ids, same words.
//
//   node home/test/phrasecopy.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { PHRASE_COPY } from "../web/static/phrasecopy.js";

const swiftPath = fileURLToPath(new URL("../../ios/LChatCore/Sources/LChatCore/PhraseCopy.swift", import.meta.url));
const src = readFileSync(swiftPath, "utf8");

const begin = src.indexOf("// BEGIN PHRASE_COPY");
const end = src.indexOf("// END PHRASE_COPY");
assert.ok(begin >= 0 && end > begin, "PhraseCopy.swift must keep its BEGIN/END PHRASE_COPY markers");

const native = {};
const LINE = /^\s*"([^"\\]+)":\s*"((?:[^"\\]|\\.)*)",\s*$/;
for (const line of src.slice(begin, end).split("\n").slice(1)) {
  if (!line.trim()) continue;
  const m = LINE.exec(line);
  assert.ok(m, "unparseable PhraseCopy.swift line: " + line.trim());
  assert.ok(!(m[1] in native), "duplicate id in PhraseCopy.swift: " + m[1]);
  // Swift's \" and \\ escapes read the same as JSON's.
  native[m[1]] = JSON.parse('"' + m[2] + '"');
}

assert.deepEqual(native, PHRASE_COPY);
console.log("phrasecopy: " + Object.keys(native).length + " native strings match the web table");
