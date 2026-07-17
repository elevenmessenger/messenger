// 🤖 Pure logic for the sealed search index (docs/sealed-search-index.md) —
// tokenizing, shard bucketing, posting merge/intersection, verification, and
// snippets. No DOM, no IndexedDB, no crypto: everything here is Node-tested
// (test/searchcore.test.mjs). Query semantics are word-prefix AND — each
// query term must prefix-match an indexed word — matching what FTS5 gives
// native apps and what every mainstream mail/chat search does.

export const INDEX_SCHEMA = 1;
const MAX_TERM = 64;

let segmenter;

// tokenize returns the unique, lowercased word tokens of a text. Uses the
// built-in Intl.Segmenter (no dependencies rule); the regex fallback keeps
// old engines working with the same rough shape.
export function tokenize(text) {
  if (!text) return [];
  const out = new Set();
  const lower = String(text).toLowerCase();
  if (typeof Intl !== "undefined" && Intl.Segmenter) {
    segmenter ??= new Intl.Segmenter(undefined, { granularity: "word" });
    for (const s of segmenter.segment(lower)) {
      if (s.isWordLike) {
        const t = s.segment.trim();
        if (t && t.length <= MAX_TERM) out.add(t);
      }
    }
  } else {
    for (const t of lower.split(/[^\p{L}\p{N}]+/u)) {
      if (t && t.length <= MAX_TERM) out.add(t);
    }
  }
  return [...out];
}

// htmlToText mirrors the server's textPreview flattening so indexed text and
// verified text agree for HTML bodies.
export function htmlToText(html) {
  if (!html) return "";
  let t = String(html).replace(/<[^>]*>/g, " ");
  t = t.replace(/&nbsp;/g, " ").replace(/&amp;/g, "&").replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">").replace(/&#39;/g, "'").replace(/&quot;/g, '"');
  return t.replace(/\s+/g, " ").trim();
}

// shardKey buckets a term by its 2-character normalized prefix — enough
// spread that a query decrypts one small shard, not the whole dictionary.
export function shardKey(term) {
  return (term + "__").slice(0, 2);
}

// shardKeysForQueryTerm: a 2+ char query term lives in exactly one shard; a
// 1-char term may prefix terms across every shard sharing its first char, so
// the caller filters its known shard ids with this predicate.
export function shardMatchesQueryTerm(shardId, queryTerm) {
  return queryTerm.length >= 2 ? shardId === shardKey(queryTerm) : shardId.startsWith(queryTerm);
}

// A shard is { terms: { term: [[docKey, convId, at], …] } }. docKey is
// "m:<id>" (message) or "c:<id>" (comment). Merge dedupes by docKey.
export function mergeIntoShard(shard, term, posting) {
  const list = (shard.terms[term] ??= []);
  const [docKey] = posting;
  if (!list.some((p) => p[0] === docKey)) list.push(posting);
}

// collectCandidates: within one decrypted shard, gather postings for every
// indexed term the query term prefix-matches. Returns docKey → [convId, at].
export function collectCandidates(shard, queryTerm, into = new Map()) {
  for (const [term, postings] of Object.entries(shard.terms)) {
    if (!term.startsWith(queryTerm)) continue;
    for (const [docKey, convId, at] of postings) {
      if (!into.has(docKey)) into.set(docKey, [convId, at]);
    }
  }
  return into;
}

// intersectCandidates ANDs the per-term candidate maps.
export function intersectCandidates(maps) {
  if (maps.length === 0) return new Map();
  let acc = maps[0];
  for (const m of maps.slice(1)) {
    const next = new Map();
    for (const [k, v] of acc) if (m.has(k)) next.set(k, v);
    acc = next;
  }
  return acc;
}

// matchesAllTerms is the verification matcher: postings are hints, so every
// hit re-checks the real decrypted text before display. Word-prefix AND,
// same tokenizer as indexing — "ana" matches "analysis", never "banana".
export function matchesAllTerms(queryTerms, text) {
  const tokens = tokenize(text);
  return queryTerms.every((qt) => tokens.some((tok) => tok.startsWith(qt)));
}

// docText builds the one string a document is indexed AND verified against.
// kind "m": subject, body (text, else flattened HTML), correspondent names/
// addresses. kind "c": the note text plus its author's name.
export function docText(kind, payload, authorName = "") {
  if (!payload) return "";
  if (kind === "c") return [payload.text || "", authorName].join(" ");
  const parts = [payload.subject || "", payload.text || htmlToText(payload.html || "")];
  for (const a of [payload.from, ...(payload.to || []), ...(payload.cc || [])]) {
    if (a) parts.push(a.name || "", a.email || "");
  }
  parts.push(authorName);
  return parts.join(" ");
}

// snippet returns { before, match, after } around the first place any query
// term hits, for <mark>-style rendering without innerHTML.
export function snippet(text, queryTerms, width = 90) {
  const lower = text.toLowerCase();
  let best = -1;
  let len = 0;
  for (const qt of queryTerms) {
    // Prefer a word-boundary hit (that's what actually matched); fall back
    // to the first raw occurrence.
    const re = new RegExp(`(?:^|[^\\p{L}\\p{N}])(${qt.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")})`, "u");
    const m = re.exec(lower);
    const at = m ? m.index + m[0].indexOf(m[1]) : lower.indexOf(qt);
    if (at >= 0 && (best === -1 || at < best)) {
      best = at;
      len = qt.length;
    }
  }
  if (best === -1) return { before: text.slice(0, width), match: "", after: "" };
  const start = Math.max(0, best - Math.floor(width / 3));
  const end = Math.min(text.length, best + len + width);
  return {
    before: (start > 0 ? "…" : "") + text.slice(start, best),
    match: text.slice(best, best + len),
    after: text.slice(best + len, end) + (end < text.length ? "…" : ""),
  };
}
