// Tests for text formatting (link detection, file sizes).  node test/format.test.mjs
import assert from "node:assert/strict";
import { tokenizeText, formatBytes } from "../web/static/format.js";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.message));
    failures++;
  }
}

// Reconstructing the token texts must always equal the input (no data lost).
function roundtrip(text) {
  return tokenizeText(text)
    .map((t) => t.text)
    .join("");
}

await test("plain text has no links and round-trips", () => {
  const toks = tokenizeText("just a normal message");
  assert.equal(toks.length, 1);
  assert.equal(toks[0].href, undefined);
  assert.equal(roundtrip("just a normal message"), "just a normal message");
});

await test("https URL becomes a link", () => {
  const toks = tokenizeText("see https://example.com/page now");
  const link = toks.find((t) => t.href);
  assert.equal(link.text, "https://example.com/page");
  assert.equal(link.href, "https://example.com/page");
});

await test("bare www. gets an https href", () => {
  const link = tokenizeText("go to www.example.com").find((t) => t.href);
  assert.equal(link.text, "www.example.com");
  assert.equal(link.href, "https://www.example.com");
});

await test("trailing punctuation is not part of the link", () => {
  const toks = tokenizeText("look at https://example.com.");
  const link = toks.find((t) => t.href);
  assert.equal(link.href, "https://example.com");
  assert.equal(roundtrip("look at https://example.com."), "look at https://example.com.");
});

await test("a URL in parentheses keeps the paren out of the link", () => {
  const toks = tokenizeText("(https://example.com)");
  const link = toks.find((t) => t.href);
  assert.equal(link.href, "https://example.com");
  assert.equal(roundtrip("(https://example.com)"), "(https://example.com)");
});

await test("javascript: scheme is NOT linkified", () => {
  const toks = tokenizeText("javascript:alert(1)");
  assert.ok(!toks.some((t) => t.href));
});

await test("multiple links in one message", () => {
  const links = tokenizeText("a https://one.com b http://two.com c").filter((t) => t.href);
  assert.equal(links.length, 2);
});

await test("newlines and text are preserved around links", () => {
  const input = "line1\nhttps://x.com\nline3";
  assert.equal(roundtrip(input), input);
});

await test("formatBytes is human readable", () => {
  assert.equal(formatBytes(500), "500 B");
  assert.equal(formatBytes(1536), "1.5 KB");
  assert.equal(formatBytes(5 * 1024 * 1024), "5.0 MB");
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
