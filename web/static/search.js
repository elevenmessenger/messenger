// 🤖 The sealed search index, browser half (docs/sealed-search-index.md).
//
// Invariants held here:
// - Never plaintext at rest: IndexedDB holds the same ciphertext rows the
//   server holds ("rows") plus index shards sealed under a device-local,
//   non-extractable AES key ("shards"/"meta"). A disk image of this profile
//   reads like the server's database: blobs.
// - The index is a cache, never truth: schema/team mismatch → drop and
//   rebuild from the feed; sign-out deletes the whole database.
// - Postings are hints: every hit re-decrypts its row and re-verifies the
//   match (searchcore.matchesAllTerms) before display.
// - The query never leaves the device; the server only ever served blobs.

import { openSealed, newLocalKey, localSealBytes, localOpenBytes } from "./crypto.js";
import { api } from "./api.js";
import {
  INDEX_SCHEMA, tokenize, shardKey, shardMatchesQueryTerm, mergeIntoShard,
  collectCandidates, intersectCandidates, matchesAllTerms, docText, snippet,
} from "./searchcore.js";

const DB_NAME = "jelly-store";

let dbPromise;

function idb() {
  dbPromise ??= new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => {
      const db = req.result;
      db.createObjectStore("rows");   // "m:<id>"/"c:<id>"/"v:<id>" → ciphertext row
      db.createObjectStore("shards"); // 2-char prefix → sealed shard bytes
      db.createObjectStore("meta");   // schema version, team pub, watermarks, key
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  return dbPromise;
}

function tx(db, store, mode, fn) {
  return new Promise((resolve, reject) => {
    const t = db.transaction(store, mode);
    const result = fn(t.objectStore(store));
    t.oncomplete = () => resolve(result?.result ?? result);
    t.onerror = () => reject(t.error);
  });
}

function reqResult(request) {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

async function getMeta(db, key) {
  return reqResult(db.transaction("meta").objectStore("meta").get(key));
}
async function putMeta(db, key, value) {
  return tx(db, "meta", "readwrite", (s) => s.put(value, key));
}

// deleteLocalStore wipes everything at sign-out — the index dies with the
// session, like Eleven's store.
export function deleteLocalStore() {
  dbPromise = undefined;
  return new Promise((resolve) => {
    const req = indexedDB.deleteDatabase(DB_NAME);
    req.onsuccess = req.onerror = req.onblocked = () => resolve();
  });
}

async function localKey(db) {
  let key = await getMeta(db, "idx-key");
  if (!key) {
    key = await newLocalKey(); // non-extractable; structured-clones into IDB
    await putMeta(db, "idx-key", key);
  }
  return key;
}

async function loadShard(db, key, id) {
  const sealed = await reqResult(db.transaction("shards").objectStore("shards").get(id));
  if (!sealed) return { terms: {} };
  try {
    const pt = await localOpenBytes(key, sealed);
    return JSON.parse(new TextDecoder().decode(pt));
  } catch {
    return { terms: {} }; // undecryptable shard = lost cache, rebuilt lazily
  }
}

async function saveShard(db, key, id, shard) {
  const sealed = await localSealBytes(key, new TextEncoder().encode(JSON.stringify(shard)));
  return tx(db, "shards", "readwrite", (s) => s.put(sealed, id));
}

// ---- indexing ----------------------------------------------------------------

export const status = { indexed: 0, busy: false, done: false };

let indexing = null; // single-flight

// ensureIndex walks /api/index-feed from the stored watermarks, caches the
// ciphertext rows, and folds decrypted terms into sealed shards. Incremental
// and resumable; safe to call on every poll bump.
export function ensureIndex(ctx) {
  indexing ??= runIndexer(ctx).finally(() => { indexing = null; });
  return indexing;
}

async function runIndexer(ctx) {
  const db = await idb();

  // The cache is only valid for this schema and this team's key.
  const stamp = `${INDEX_SCHEMA}:${ctx.boot.team.pub}`;
  if ((await getMeta(db, "stamp")) !== stamp) {
    await tx(db, "shards", "readwrite", (s) => s.clear());
    await tx(db, "rows", "readwrite", (s) => s.clear());
    await tx(db, "meta", "readwrite", (s) => s.clear());
    await putMeta(db, "stamp", stamp);
  }
  const key = await localKey(db);
  status.indexed = (await getMeta(db, "count")) || 0;
  status.busy = true;
  status.done = false;

  const members = new Map((ctx.boot.members || []).map((m) => [m.id, m.name]));
  let wmM = (await getMeta(db, "wm-messages")) || 0;
  let wmC = (await getMeta(db, "wm-comments")) || 0;

  try {
    for (;;) {
      const page = await api.get(`/api/index-feed?since_message=${wmM}&since_comment=${wmC}&limit=300`);
      const pending = new Map(); // shardId → [term, posting][]
      const rowPuts = [];

      for (const c of page.conversations || []) {
        rowPuts.push([`v:${c.id}`, { sealed: c.subject_sealed }]);
      }
      const docs = [
        ...(page.messages || []).map((m2) => ({ kind: "m", row: m2, at: m2.sent_at })),
        ...(page.comments || []).map((c) => ({ kind: "c", row: c, at: c.created_at })),
      ];
      for (const { kind, row, at } of docs) {
        rowPuts.push([`${kind}:${row.id}`, {
          conversation_id: row.conversation_id, sealed: row.sealed, at,
          member_id: row.member_id || 0, inbound: row.inbound ?? false,
        }]);
        let payload = null;
        try {
          payload = await openSealed(ctx.session.priv, row.sealed);
        } catch {} // unreadable row: cached, never indexed — verify would drop it anyway
        if (payload) {
          const text = docText(kind, payload, members.get(row.member_id) || "");
          const docKey = `${kind}:${row.id}`;
          for (const term of tokenize(text)) {
            const sid = shardKey(term);
            (pending.get(sid) ?? pending.set(sid, []).get(sid)).push([term, [docKey, row.conversation_id, at]]);
          }
        }
        status.indexed++;
      }

      // One readwrite pass for the rows, then read-modify-write each shard.
      await tx(db, "rows", "readwrite", (s) => rowPuts.forEach(([k, v]) => s.put(v, k)));
      for (const [sid, entries] of pending) {
        const shard = await loadShard(db, key, sid);
        for (const [term, posting] of entries) mergeIntoShard(shard, term, posting);
        await saveShard(db, key, sid, shard);
      }
      if (page.messages?.length) wmM = page.messages[page.messages.length - 1].id;
      if (page.comments?.length) wmC = page.comments[page.comments.length - 1].id;
      await putMeta(db, "wm-messages", wmM);
      await putMeta(db, "wm-comments", wmC);
      await putMeta(db, "count", status.indexed);

      if (page.done) break;
      await new Promise((r) => setTimeout(r, 50)); // stay polite to the UI thread
    }
    status.done = true;
  } finally {
    status.busy = false;
  }
}

// ---- querying ------------------------------------------------------------------

const VERIFY_POOL = 200; // candidates decrypted per query before the top-50 cut
const RESULT_LIMIT = 50;

// runSearch: terms → shards → postings (prefix-matched, AND-intersected) →
// newest-first candidates → decrypt + verify each hit → snippets. Results
// come back grouped per conversation.
export async function runSearch(ctx, query) {
  const terms = tokenize(query);
  if (terms.length === 0) return { groups: [], terms };
  const db = await idb();
  const key = await localKey(db);

  const shardIds = await reqResult(db.transaction("shards").objectStore("shards").getAllKeys());
  const perTerm = [];
  for (const qt of terms) {
    const into = new Map();
    for (const sid of shardIds) {
      if (!shardMatchesQueryTerm(sid, qt)) continue;
      collectCandidates(await loadShard(db, key, sid), qt, into);
    }
    perTerm.push(into);
    if (into.size === 0) return { groups: [], terms }; // AND with nothing = nothing
  }
  const candidates = [...intersectCandidates(perTerm)]
    .sort((a, b) => b[1][1] - a[1][1])
    .slice(0, VERIFY_POOL);

  const members = new Map((ctx.boot.members || []).map((m) => [m.id, m.name]));
  // Fetch candidate rows before any crypto: an IDB transaction goes inactive
  // across non-IDB awaits, so each get opens its own.
  const candidateRows = await Promise.all(candidates.map(([docKey]) =>
    reqResult(db.transaction("rows").objectStore("rows").get(docKey))));
  const hits = [];
  for (let i = 0; i < candidates.length; i++) {
    if (hits.length >= RESULT_LIMIT) break;
    const [docKey] = candidates[i];
    const row = candidateRows[i];
    if (!row) continue;
    let payload = null;
    try {
      payload = await openSealed(ctx.session.priv, row.sealed);
    } catch {
      continue;
    }
    const kind = docKey[0];
    const authorName = members.get(row.member_id) || "";
    const text = docText(kind, payload, authorName);
    if (!matchesAllTerms(terms, text)) continue; // hints re-verified, always
    const bodyText = kind === "c" ? (payload.text || "") : (payload.text || (payload.html ? docText("m", { html: payload.html }) : ""));
    hits.push({
      docKey, kind,
      convId: row.conversation_id,
      at: row.at,
      who: kind === "c" ? authorName : (payload.from?.name || payload.from?.email || authorName),
      isNote: kind === "c",
      snippet: snippet(bodyText && matchesAllTerms(terms, bodyText) ? bodyText : text, terms),
    });
  }

  // Group by conversation, newest hit first, with decrypted subjects.
  const groups = [];
  const byConv = new Map();
  for (const h of hits) {
    let g = byConv.get(h.convId);
    if (!g) {
      g = { convId: h.convId, at: h.at, hits: [] };
      byConv.set(h.convId, g);
      groups.push(g);
    }
    g.hits.push(h);
    g.at = Math.max(g.at, h.at);
  }
  for (const g of groups) {
    const conv = await reqResult(db.transaction("rows").objectStore("rows").get(`v:${g.convId}`));
    if (conv?.sealed) {
      try {
        g.subject = (await openSealed(ctx.session.priv, conv.sealed))?.subject;
      } catch {}
    }
    g.subject ||= "(no subject)";
  }
  groups.sort((a, b) => b.at - a.at);
  return { groups, terms };
}
