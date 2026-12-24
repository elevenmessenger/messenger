// 🤖 Lockout copy drift gate: the native apps carry the same strings in ios/LChatCore/Sources/LChatCore/LockoutCopy.swift; this reads
// that table with a line regex (one `"id": "text",` per line between the
// BEGIN/END markers — no Swift parser needed) and requires it to equal
// home/web/static/lockoutcopy.js's LOCKOUT_COPY exactly: same ids, same words, but for the two in APART.
//
//   node home/test/lockoutcopy.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { LOCKOUT_COPY } from "../web/static/lockoutcopy.js";

const swiftPath = fileURLToPath(new URL("../../ios/LChatCore/Sources/LChatCore/LockoutCopy.swift", import.meta.url));
const src = readFileSync(swiftPath, "utf8");

const begin = src.indexOf("// BEGIN LOCKOUT_COPY");
const end = src.indexOf("// END LOCKOUT_COPY");
assert.ok(begin >= 0 && end > begin, "LockoutCopy.swift must keep its BEGIN/END LOCKOUT_COPY markers");

const native = {};
const LINE = /^\s*"([^"\\]+)":\s*"((?:[^"\\]|\\.)*)",\s*$/;
for (const line of src.slice(begin, end).split("\n").slice(1)) {
  if (!line.trim()) continue;
  const m = LINE.exec(line);
  assert.ok(m, "unparseable LockoutCopy.swift line: " + line.trim());
  assert.ok(!(m[1] in native), "duplicate id in LockoutCopy.swift: " + m[1]);
  // Swift's \" and \\ escapes read the same as JSON's.
  native[m[1]] = JSON.parse('"' + m[2] + '"');
}

// The two that don't match, and what the apps say meanwhile. fresh.1 stays apart:
// an app saves the spaces it holds by itself, so the web's words are wrong there.
// fresh.rejoin.sub goes to the apps with their next version, and then leaves here.
const APART = {
  "fresh.1": "Your current spaces stay as they are. You rejoin each one with a new invite.",
  "fresh.rejoin.sub": "Ask someone in each space for a new invite. Each one you join lands here.",
};
for (const [id, words] of Object.entries(APART)) assert.notEqual(LOCKOUT_COPY[id], words, id + " is the same everywhere, so take it out of APART");
assert.deepEqual(native, { ...LOCKOUT_COPY, ...APART });

// The page: every data-lc names a real string, and where the page carries the
// words itself (they show before any of this loads) they are the same words.
const page = readFileSync(fileURLToPath(new URL("../web/pages/index.html", import.meta.url)), "utf8");
for (const [, id, words] of page.matchAll(/data-lc="([^"]+)">([^<]*)</g)) {
  assert.ok(id in LOCKOUT_COPY, "index.html names a string that doesn't exist: " + id);
  if (words) assert.equal(words, LOCKOUT_COPY[id], "index.html's words for " + id);
}
// …and home.js's two literals (the lazy table may be the thing that failed).
const home = readFileSync(fileURLToPath(new URL("../web/static/home.js", import.meta.url)), "utf8");
for (const id of ["out.loadFailed", "fresh.elsewhere"]) {
  assert.ok(home.includes('"' + LOCKOUT_COPY[id].replace("{device}", "browser") + '"'), "home.js's words for " + id);
}
console.log("lockoutcopy: " + Object.keys(native).length + " native strings checked against the web table");
