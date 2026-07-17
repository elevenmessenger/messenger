# 🤖 Sealed search index — Jelly implementation

**Status: built.** This is Eleven's sealed-search-index design (2026-07-14,
`origin/main:docs/sealed-search-index.md` in git history) carried onto the
Jelly branch. The invariants transfer unchanged; the shapes adapt to mail.
Read the original for the full rationale (sizing math, trigram rejection,
native FTS5 comparison) — this page documents what exists *here*.

## Invariants (held, verbatim from the design)

- **Search is local.** The query never leaves the device; the server never
  gains a search surface. The only server addition is `GET /api/index-feed`
  (`search.go`), a rowid-paged bulk feed of the **same ciphertext rows** the
  conversation endpoints already serve — blobs in bulk, no new knowledge.
  Server-side search, including searchable encryption, stays permanently off
  the table.
- **Never plaintext at rest in web storage.** IndexedDB (`jelly-store`) holds
  ciphertext rows and index shards sealed under a **device-local,
  non-extractable AES-GCM key** (`crypto.js § device-local sealing`,
  `iv(12)‖ct`, the CryptoKey structured-cloned into the same DB). A term list
  is readable content; it never touches disk in the clear.
- **The index is a cache, never truth.** Stamped with schema version + team
  public key; mismatch → drop and rebuild from the feed. Sign-out deletes the
  whole database (`deleteLocalStore`).
- **Postings are hints.** Every hit re-decrypts its row from the local store
  and re-verifies with the real matcher before display, so stale postings
  fall out silently instead of needing synchronous index maintenance.
- **No dependencies, no build step.** Tokenization is the built-in
  `Intl.Segmenter`; plain ES modules throughout.

## Shape (Jelly's adaptation)

Jelly's client had no local store at all — Eleven's design assumes the
`store.js` ciphertext cache exists — so the store arrives with the index:

- **`rows`**: `m:<id>` / `c:<id>` / `v:<id>` → the sealed message / comment /
  conversation-subject blob plus structural fields, exactly as the server
  holds them. Fed by `/api/index-feed` watermarks (`wm-messages`,
  `wm-comments`), so indexing is incremental and resumable.
- **`shards`**: terms bucketed by 2-character normalized prefix → sealed
  `{ terms: { term: [[docKey, convId, at], …] } }`. (JSON postings, not
  delta-encoded — right-sized for team mail; the original design's encoding
  matters at 2M-row chat scale.)
- **`meta`**: stamp, watermarks, doc count, the local CryptoKey.

**Semantics: word-prefix AND** — each query term must prefix-match an indexed
word ("ana" finds "analysis", never "banana"), aligning web with what FTS5
would give native apps. Indexed text per message: subject, body (text, else
flattened HTML), correspondent names/addresses; per comment: text + author
name (`searchcore.docText` is the single definition, used by both indexing
and verification).

**Write path**: `ensureIndex` (single-flight) walks the feed after boot and
on every poll bump — Jelly's equivalent of piggybacking on the backfill
`onPage` hook. **Query path**: segment → decrypt only the shards the terms
land in → intersect → decrypt candidate rows newest-first (pool 200) →
verify → top 50, grouped per conversation with `<mark>` snippets.

Module layout: `searchcore.js` (pure logic, Node-tested by
`test/searchcore.test.mjs`), `search.js` (IndexedDB + crypto + feed),
`app.js § search` (UI). Feed contract pinned by `TestIndexFeed`.

## What sealing buys here — same bar as the original

Disk images, synced browser profiles, and IndexedDB strolls see only
ciphertext — the same at-rest level as the sealed mail beside it. It does not
defend a runtime same-origin attacker; neither does anything else in the
client (the team key lives in the same origin). The sealed index adds **no
new exposure class** — that's the bar, and why a plaintext web index was
rejected.

## Not built (deliberate)

- **Compaction** (original P2): nothing here deletes or edits messages yet,
  and verification already drops stale hints; revisit when tombstones exist.
- **Module-worker indexing**: the 50 ms inter-page yield keeps the UI fine at
  team-mail scale; a Worker is an implementation freedom the design reserves.
- **`from:` / `in:` filters, phrases** (original P3): the entry points exist
  (`docText` fields, positional postings) — add on demand.
