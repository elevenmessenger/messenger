// Media, Links & Docs — the pure extraction + in-memory per-thread index
// behind the thread's media overlay (mediaview.js). Same posture as the
// search index (search.js): rows decrypt lazily into MEMORY, never to disk —
// the store deliberately holds only ciphertext at rest. decryptRow is
// injected so this module stays free of keys and Node-testable.
// Relative import: Node tests load this file directly.
import { tokenizeText, blockTokens } from "./format.js";

// One decrypted payload -> its media/links/docs entries, or null when the
// message contributes nothing. Typed app events and reactions are invisible
// here (same rule as search); tombstones never reach us (index skips them).
export function extractEntries(data, meta) {
  if (!data || data.type) return null;
  const base = { sid: meta.id, ts: data.ts || meta.ts || 0, uid: data.uid || "", name: data.name || "" };
  const media = [];
  const docs = [];
  const links = [];
  for (const a of data.attachments || []) {
    if (!a || !a.id) continue;
    const t = a.type || "";
    if (t.startsWith("image/") || t.startsWith("video/")) media.push({ ...base, att: a });
    else docs.push({ ...base, att: a });
  }
  // Every link in the prose — the feed previews only the first (firstLink),
  // but the Links tab is an inventory. Fenced code is skipped for the same
  // reason firstLink skips it: a URL pasted as code isn't a shared link.
  if (data.text) {
    for (const b of blockTokens(data.text)) {
      if (b.type === "code") continue;
      for (const tok of tokenizeText(b.text)) if (tok.href) links.push({ ...base, url: tok.href });
    }
  }
  if (!media.length && !docs.length && !links.length) return null;
  return { media, links, docs };
}

export function monthLabel(ts) {
  return new Date(ts).toLocaleDateString([], { month: "long", year: "numeric" });
}

// Group an already-sorted (newest-first) entry list into month sections.
// Consecutive grouping is enough BECAUSE the input is sorted.
export function bucketByMonth(entries) {
  const out = [];
  for (const e of entries) {
    const d = new Date(e.ts || 0);
    const key = d.getFullYear() + "-" + String(d.getMonth() + 1).padStart(2, "0");
    if (!out.length || out[out.length - 1].key !== key) out.push({ key, label: monthLabel(e.ts || 0), items: [] });
    out[out.length - 1].items.push(e);
  }
  return out;
}

export class ThreadMediaIndex {
  constructor(decryptRow) {
    this.decryptRow = decryptRow; // async (row, tid) -> payload | null
    this.threads = new Map(); // tid -> { seen:Set<sid>, media:[], links:[], docs:[] }
  }

  bucket(tid) {
    let b = this.threads.get(tid);
    if (!b) {
      b = { seen: new Set(), media: [], links: [], docs: [] };
      this.threads.set(tid, b);
    }
    return b;
  }

  // Fold rows not yet seen. Idempotent per sid; a failed decrypt still marks
  // seen (same as search — a row that won't decrypt now won't decrypt later).
  async ensureThread(tid, rows) {
    const b = this.bucket(tid);
    for (const row of rows || []) {
      if (!row || !row.id || b.seen.has(row.id) || row.tombstone_of) continue;
      b.seen.add(row.id);
      let data = null;
      try {
        data = await this.decryptRow(row, tid);
      } catch {}
      if (!data) continue;
      const ex = extractEntries(data, { id: row.id, ts: (row.created_at || 0) * 1000 });
      if (!ex) continue;
      b.media.push(...ex.media);
      b.links.push(...ex.links);
      b.docs.push(...ex.docs);
    }
    for (const k of ["media", "links", "docs"]) b[k].sort((x, y) => y.sid - x.sid);
  }

  // Moderation filters at QUERY time so un-muting needs no re-scan.
  tab(tid, name, { hiddenUids }) {
    return this.bucket(tid)[name].filter((e) => !hiddenUids.has(e.uid));
  }

  counts(tid, opts) {
    return {
      media: this.tab(tid, "media", opts).length,
      links: this.tab(tid, "links", opts).length,
      docs: this.tab(tid, "docs", opts).length,
    };
  }

  // An edit re-extracts (links can change); a delete just never re-folds.
  invalidate(tid, sid) {
    const b = this.threads.get(tid);
    if (!b) return;
    b.seen.delete(sid);
    for (const k of ["media", "links", "docs"]) b[k] = b[k].filter((e) => e.sid !== sid);
  }

  dropThread(tid) {
    this.threads.delete(tid);
  }
}

// Search within a tab: a case-insensitive substring over what each entry
// actually shows — the sender's name (every tab), the URL and its unfurl
// title (links; `titleFor(url)` returns the title if it's been fetched, else
// ""), and the filename (docs, and media that carry one). Empty/blank query =
// everything. Pure, so the three UIs share one definition of "matches".
export function filterEntries(entries, query, titleFor = () => "") {
  const q = (query || "").trim().toLowerCase();
  if (!q) return entries;
  return entries.filter((e) => {
    if ((e.name || "").toLowerCase().includes(q)) return true;
    if (e.url) {
      if (e.url.toLowerCase().includes(q)) return true;
      if ((titleFor(e.url) || "").toLowerCase().includes(q)) return true;
    }
    if (e.att && (e.att.name || "").toLowerCase().includes(q)) return true;
    return false;
  });
}
