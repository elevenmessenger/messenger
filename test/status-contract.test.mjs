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
// One dry-run fixture per capacity band (STATUS_DRY_CAPACITY=… regenerates
// them) — the abstract derivation is pinned at every level.
const fleetGF = JSON.parse(read("test/status-fixtures/fleet-getting-full.json"));
const fleetAC = JSON.parse(read("test/status-fixtures/fleet-at-capacity.json"));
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
// The carbon tally is COMMITTED data (accrued by tools/carbon-tally.mjs), not
// dry-run output — the real file is its own fixture.
const carbon = JSON.parse(read("web/status/carbon.json"));
const carbonHtml = read("web/status/carbon.html");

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

await test("carbon page fields all exist in the committed carbon.json", () => {
  for (const f of fields(carbonHtml)) {
    assert.notEqual(resolve(carbon, f), undefined, "carbon.json is missing " + f);
  }
});

// A manifest entry nobody reads is drift too: each leaf property must appear
// in the page's render code, not just the manifest.
await test("every declared field is actually read by its page", () => {
  for (const [html, fs] of [[indexHtml, fields(indexHtml)], [booksHtml, fields(booksHtml)], [carbonHtml, fields(carbonHtml)]]) {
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
  for (const j of [fleet, fleetGF, fleetAC, books, booksDown, carbon]) {
    const s = JSON.stringify(j);
    assert.ok(!/sub_|cus_|txn_|\.example|\.sock/.test(s), "leak in " + s.slice(0, 80));
  }
});

// The carbon tally must stay internally consistent as entries accrue — the
// totals are the sum of the ledger, each entry's kg derives from its output
// tokens × the published factors, and each SOURCE's periods are chronological
// and non-overlapping (tools/carbon-tally.mjs appends strictly after that
// source's last period_end; an overlap means two branches double-counted the
// same window — drop the younger entry and re-run --write). Sources are
// anonymous name-pair labels, same rule as the fleet's box labels: the tally
// is public, so never a hostname or username.
await test("carbon tally arithmetic + per-source chronology hold", () => {
  const f = carbon.factors_mg_co2e_per_output_token;
  assert.ok(f.low < f.central && f.central < f.high, "factors ordered");
  let out = 0, kg = { low: 0, central: 0, high: 0 };
  const prevEnd = new Map();
  for (const e of carbon.entries) {
    assert.match(e.source, /^[a-z]+-[a-z]+$/, "source must be a name-pair label, got " + e.source);
    assert.ok(["measured", "extrapolated"].includes(e.basis), "basis word: " + e.basis);
    assert.ok(Date.parse(e.period_start) < Date.parse(e.period_end), "period runs forward");
    assert.ok(Date.parse(e.period_start) >= (prevEnd.get(e.source) ?? -Infinity),
      e.source + " periods overlap at " + e.period_start);
    prevEnd.set(e.source, Date.parse(e.period_end));
    for (const band of ["low", "central", "high"]) {
      const want = (e.output_tokens * f[band]) / 1e6; // mg → kg
      assert.ok(Math.abs(e["kg_" + band] - want) <= 0.06,
        "entry kg_" + band + " ≠ tokens × factor (" + e["kg_" + band] + " vs " + want.toFixed(2) + ")");
      kg[band] += e["kg_" + band];
    }
    out += e.output_tokens;
  }
  assert.equal(carbon.totals.output_tokens, out, "totals.output_tokens is the ledger sum");
  for (const band of ["low", "central", "high"]) {
    assert.ok(Math.abs(carbon.totals["kg_" + band] - kg[band]) <= 0.05,
      "totals.kg_" + band + " is the ledger sum");
  }
  assert.equal(Date.parse(carbon.updated_at), Math.max(...carbon.entries.map((e) => Date.parse(e.period_end))),
    "updated_at is the newest period_end");
});

// Capacity + hosts publish ABSTRACT levels only (Paul's call: bucketed words,
// never needles). The schema is an ALLOWLIST — any extra key under hosts /
// capacity fails, so a precise number (remaining slots, GB, percentages, cap
// values) can't ship by accident, and the level/load words themselves must be
// digit-free vocabulary entries.
const fleetShapes = [["fleet", fleet], ["fleet-getting-full", fleetGF], ["fleet-at-capacity", fleetAC]];
await test("hosts + capacity carry only the allowed abstract schema", () => {
  for (const [name, f] of fleetShapes) {
    assert.deepEqual(Object.keys(f.capacity).sort(), ["level"], name + ": capacity keys");
    assert.ok(["plenty", "getting-full", "at-capacity"].includes(f.capacity.level),
      name + ": capacity.level is a band word, got " + f.capacity.level);
    assert.deepEqual(Object.keys(f.hosts).sort(), ["boxes", "count"], name + ": hosts keys");
    assert.equal(f.hosts.count, f.hosts.boxes.length, name + ": count matches boxes");
    for (const b of f.hosts.boxes) {
      // region is optional (omitted when the operator sets none). When present
      // it must be a coarse public area — continent + country — and must never
      // read like an IP or hostname (no dots-and-digits / label.tld shapes).
      const base = ["always_on", "asleep", "awake", "label", "load"];
      if ("region" in b) {
        assert.deepEqual(Object.keys(b).sort(), base.concat("region"), name + ": box keys");
        assert.equal(typeof b.region, "string", name + ": region is a string");
        assert.ok(!/\d+\.\d+|[a-z0-9-]+\.[a-z]{2,}/i.test(b.region),
          name + ": region reads like an IP/hostname: " + b.region);
      } else {
        assert.deepEqual(Object.keys(b).sort(), base, name + ": box keys");
      }
      // Labels are anonymous ordinals — never a hostname, IP, or URL.
      assert.match(b.label, /^[a-z]+-[a-z]+$/, name + ": box label must be a name-action pair");
      assert.ok([null, "comfortable", "busy", "critical"].includes(b.load),
        name + ": box load is a band word or null, got " + b.load);
    }
    // No digit may ride in the capacity subtree — the band word is the entire
    // public surface.
    assert.ok(!/\d/.test(JSON.stringify(f.capacity)), name + ": capacity carries a number");
  }
});

// Each committed fixture set derives its band — pins the 70/90 thresholds and
// the disk-floor rule in the generator (see dry_run's capacity fixtures).
await test("capacity fixtures derive plenty / getting-full / at-capacity", () => {
  assert.equal(fleet.capacity.level, "plenty");
  assert.equal(fleetGF.capacity.level, "getting-full");
  assert.equal(fleetAC.capacity.level, "at-capacity");
  assert.equal(fleet.hosts.boxes[0].load, "comfortable");
  // getting-full is driven by the registered ratio, not memory — capacity and
  // box load are independent signals.
  assert.equal(fleetGF.hosts.boxes[0].load, "comfortable");
  assert.equal(fleetAC.hosts.boxes[0].load, "critical");
  // The STATUS_BOX_REGION seam: the dry-run's fixed coarse region rides
  // through to the box row verbatim.
  assert.equal(fleet.hosts.boxes[0].region, "EU · Germany");
});

if (failures > 0) {
  console.error(failures + " failure(s)");
  process.exit(1);
}
