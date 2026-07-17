// 🤖 Pins the sealed search index's pure logic: word-prefix AND semantics,
// shard bucketing, posting merge/intersection, verification, snippets.
import test from "node:test";
import assert from "node:assert/strict";
import {
  tokenize, htmlToText, shardKey, shardMatchesQueryTerm, mergeIntoShard,
  collectCandidates, intersectCandidates, matchesAllTerms, docText, snippet,
} from "../web/static/searchcore.js";

test("tokenize: lowercased unique words, punctuation dropped", () => {
  const toks = tokenize("The portable Hole — bounced! (portable?)");
  assert.ok(toks.includes("portable"));
  assert.ok(toks.includes("hole"));
  assert.ok(toks.includes("bounced"));
  assert.equal(toks.filter((t) => t === "portable").length, 1);
  assert.ok(!toks.includes("—"));
});

test("word-prefix AND: 'ana' matches 'analysis', never 'banana'", () => {
  assert.equal(matchesAllTerms(["ana"], "deep analysis of hammers"), true);
  assert.equal(matchesAllTerms(["ana"], "we sell banana hammers"), false);
  assert.equal(matchesAllTerms(["ham", "anal"], "analysis of hammers"), true);
  assert.equal(matchesAllTerms(["ham", "xyz"], "analysis of hammers"), false);
});

test("htmlToText flattens markup and entities", () => {
  assert.equal(htmlToText("<p>Hey&nbsp;Bob,</p><p>it &amp; broke</p>"), "Hey Bob, it & broke");
});

test("shardKey buckets by 2-char prefix; query routing honours short terms", () => {
  assert.equal(shardKey("portable"), "po");
  assert.equal(shardKey("a"), "a_");
  assert.equal(shardMatchesQueryTerm("po", "portable"), true);
  assert.equal(shardMatchesQueryTerm("po", "px"), false);
  assert.equal(shardMatchesQueryTerm("po", "p"), true);   // 1-char query fans out
  assert.equal(shardMatchesQueryTerm("qa", "p"), false);
});

test("mergeIntoShard dedupes by docKey; collect + intersect AND correctly", () => {
  const shard = { terms: {} };
  mergeIntoShard(shard, "portable", ["m:1", 10, 111]);
  mergeIntoShard(shard, "portable", ["m:1", 10, 111]); // duplicate ignored
  mergeIntoShard(shard, "portable", ["m:2", 11, 222]);
  mergeIntoShard(shard, "pox", ["m:3", 12, 333]);
  assert.equal(shard.terms["portable"].length, 2);

  const cand = collectCandidates(shard, "po");
  assert.deepEqual([...cand.keys()].sort(), ["m:1", "m:2", "m:3"]);
  const candNarrow = collectCandidates(shard, "porta");
  assert.deepEqual([...candNarrow.keys()].sort(), ["m:1", "m:2"]);

  const other = new Map([["m:2", [11, 222]], ["m:9", [9, 9]]]);
  const both = intersectCandidates([cand, other]);
  assert.deepEqual([...both.keys()], ["m:2"]);
  assert.equal(intersectCandidates([cand, new Map()]).size, 0);
});

test("docText covers subject, body, correspondents; comments cover author", () => {
  const msg = docText("m", {
    subject: "Hinge order",
    html: "<p>Squeaky hinges</p>",
    from: { email: "jenny@diycentral.test", name: "Jenny Liu" },
    to: [{ email: "orders@acmetools.test" }],
  });
  for (const term of ["hinge", "squeaky", "jenny", "diycentral", "orders"]) {
    assert.equal(matchesAllTerms([term], msg), true, term + " should be indexed");
  }
  assert.equal(matchesAllTerms(["sarah"], docText("c", { text: "ping" }, "Sarah Chen")), true);
});

test("snippet marks the first matched term with context", () => {
  const s = snippet("I threw this hole down yesterday and the item bounced back up", ["bounc"]);
  assert.equal(s.match, "bounc");
  assert.ok(s.before.endsWith("item "));
  assert.ok(s.after.startsWith("ed back up"));
  const none = snippet("nothing relevant here", ["zzz"]);
  assert.equal(none.match, "");
  assert.ok(none.before.startsWith("nothing"));
});
