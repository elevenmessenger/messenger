// 🤖 Contract test for the public status dashboards: the fields each page in
// web/status/ declares it reads (its FIELDS manifest) must exist in the JSON
// deploy/status-publish.sh generates. The fixtures in test/status-fixtures/
// are the script's own --dry-run output (fleet.json, books.json; regenerate
// with `./deploy/status-publish.sh --dry-run <dir>` after changing the
// generator) plus the hand-pinned degraded shape (books-unavailable.json,
// matching books_unavailable()). If this fails, page and generator have
// drifted — fix whichever side changed, then the fixtures.
// node test/status-contract.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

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

const read = (p) => readFileSync(new URL("../" + p, import.meta.url), "utf8");
const fleet = JSON.parse(read("test/status-fixtures/fleet.json"));
const books = JSON.parse(read("test/status-fixtures/books.json"));
const booksDown = JSON.parse(read("test/status-fixtures/books-unavailable.json"));

// Pull the FIELDS manifest out of a page's inline script.
function fields(html) {
  const m = html.match(/const FIELDS = \[([\s\S]*?)\];/);
  assert.ok(m, "page declares a FIELDS manifest");
  return [...m[1].matchAll(/"([^"]+)"/g)].map((x) => x[1]);
}

// Resolve a dotted path against an object; "seg[]" descends into the first
// element of a non-empty array (the fixture must exercise the array).
function resolve(obj, path) {
  let cur = obj;
  for (const seg of path.split(".")) {
    if (cur === null || typeof cur !== "object") return undefined;
    if (seg.endsWith("[]")) {
      cur = cur[seg.slice(0, -2)];
      if (!Array.isArray(cur) || cur.length === 0) return undefined;
      cur = cur[0];
    } else {
      cur = cur[seg];
    }
    if (cur === undefined) return undefined;
  }
  return cur;
}

const indexHtml = read("web/status/index.html");
const booksHtml = read("web/status/books.html");

await test("fleet page fields all exist in the generator's fleet.json", () => {
  for (const f of fields(indexHtml)) {
    assert.notEqual(resolve(fleet, f), undefined, "fleet.json is missing " + f);
  }
});

await test("books page fields all exist in one of the two books shapes", () => {
  for (const f of fields(booksHtml)) {
    const hit = resolve(books, f) !== undefined || resolve(booksDown, f) !== undefined;
    assert.ok(hit, "neither books.json shape has " + f);
  }
});

// A manifest entry nobody reads is drift too: each leaf property must appear
// in the page's render code, not just the manifest.
await test("every declared field is actually read by its page", () => {
  for (const [html, fs] of [[indexHtml, fields(indexHtml)], [booksHtml, fields(booksHtml)]]) {
    const body = html.slice(html.indexOf("];") + 2);
    for (const f of fs) {
      const leaf = f.split(".").pop().replace("[]", "");
      assert.ok(body.includes(leaf), "manifest field " + f + " is never used");
    }
  }
});

// The degraded shape must be renderable: available flips the page, reason is
// the message.
await test("degraded books shape carries available:false + reason", () => {
  assert.equal(booksDown.available, false);
  assert.equal(typeof booksDown.reason, "string");
});

// Privacy re-check on the committed fixtures (the dry-run asserts this too —
// belt and suspenders on what's in git): no fixture hostname, subscription,
// customer, or transaction id may appear in published output.
await test("fixtures contain no per-payer ids or hostnames", () => {
  for (const j of [fleet, books, booksDown]) {
    const s = JSON.stringify(j);
    assert.ok(!/sub_|cus_|txn_|\.example|\.sock/.test(s), "leak in " + s.slice(0, 80));
  }
});

if (failures > 0) {
  console.error(failures + " failure(s)");
  process.exit(1);
}
