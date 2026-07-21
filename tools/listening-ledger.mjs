#!/usr/bin/env node
// 🤖 Accrues a contributor's session listening log into the public listening
// ledger (web/status/listening.json — the "what was playing while it was
// built" companion to the carbon/prompt ledgers; page: listening.html).
//
//   node tools/listening-ledger.mjs <session.tsv> [--listener "Full Name"]
//
// The input TSV is written by a session's Apple Music logger, one row per
// track change:
//   ISO time \t track \t artist \t album [\t kind \t context \t shuffle \t stream]
// (the four signal columns are optional — legacy rows default to a streamed
// catalog track with no queue context).
//
// Accrual rules, mirrored by the page and the contract test:
// - A track counts only if it held ≥60s before the next change (skips never
//   publish); the final row of a still-running session is kept.
// - Rows merge by (ts, track) — re-runs and multiple sessions never
//   double-count; the ledger stays sorted oldest-first.
// - Apple ids for the song.link/album.link links come from the iTunes Search
//   API; album art is inlined as a small data URI because the status pages
//   allow NO external hosts (same rule as contributor avatars).
// - Listener names use the ssh-operators.json naming (public already).
import { readFileSync, writeFileSync } from "node:fs";

const args = process.argv.slice(2);
const li = args.indexOf("--listener");
const LISTENER = li >= 0 ? args[li + 1] : "Paul Campbell";
const tsvPath = args.find((a) => a.endsWith(".tsv"));
if (!tsvPath) {
  console.error("usage: node tools/listening-ledger.mjs <session.tsv> [--listener \"Full Name\"]");
  process.exit(1);
}
const ledgerPath = new URL("../web/status/listening.json", import.meta.url);

const MIN_MS = 60_000;
let rows = readFileSync(tsvPath, "utf8").trim().split("\n").filter(Boolean)
  .map((l) => l.split("\t"))
  .filter((c) => c.length >= 4)
  .map(([ts, track, artist, album, kind = "URL track", context = "-", shuffle = "false", stream = "-"]) =>
    ({ ts, track, artist, album, kind, context, shuffle: shuffle === "true", stream }));
rows = rows.filter((r, i) => !rows[i + 1] || new Date(rows[i + 1].ts) - new Date(r.ts) >= MIN_MS)
  .filter((r, i, a) => i === 0 || !(r.track === a[i - 1].track && r.artist === a[i - 1].artist));

// What Music admits about how a track was chosen: a queue or radio names
// itself; a bare catalog stream could be a direct pick OR autoplay, and the
// ledger says so rather than guessing.
const choiceOf = (r) => {
  let label;
  if (r.stream !== "-") label = "radio";
  else if (r.context !== "-") label = "queued: " + r.context;
  else label = "picked or autoplay";
  return r.shuffle ? label + " · shuffle" : label;
};
const sourceOf = (r) =>
  r.kind === "file track" ? "local file" : r.kind === "shared track" ? "library" : "Apple Music";

let ledger = { updated_at: "", tracks: [] };
try { ledger = JSON.parse(readFileSync(ledgerPath, "utf8")); } catch { /* first accrual */ }
const seen = new Set(ledger.tracks.map((t) => t.ts + "\t" + t.track));

// Resolve ids + art once per new unique song; known songs reuse the ledger's
// own earlier rows as the cache.
const known = new Map(ledger.tracks.map((t) => [t.track + " — " + t.artist, t]));
let added = 0;
for (const r of rows) {
  const iso = new Date(r.ts).toISOString();
  if (seen.has(iso + "\t" + r.track)) continue;
  const key = r.track + " — " + r.artist;
  let hit = known.get(key);
  if (!hit) {
    hit = { song_id: null, album_id: null, art: null };
    try {
      const q = encodeURIComponent(r.track + " " + r.artist);
      const res = await fetch("https://itunes.apple.com/search?term=" + q + "&entity=song&limit=1");
      const s = (await res.json()).results?.[0];
      if (s) {
        hit.song_id = s.trackId ?? null;
        hit.album_id = s.collectionId ?? null;
        if (s.artworkUrl100) {
          const art = await fetch(s.artworkUrl100);
          hit.art = "data:image/jpeg;base64," + Buffer.from(await art.arrayBuffer()).toString("base64");
        }
      }
    } catch { /* offline accrual: links/art stay null, honest */ }
  }
  ledger.tracks.push({
    ts: iso, track: r.track, artist: r.artist, album: r.album,
    listener: LISTENER, source: sourceOf(r), choice: choiceOf(r),
    song_id: hit.song_id, album_id: hit.album_id, art: hit.art,
  });
  known.set(key, hit);
  added++;
}

ledger.tracks.sort((a, b) => a.ts.localeCompare(b.ts));
ledger.updated_at = ledger.tracks.length ? ledger.tracks[ledger.tracks.length - 1].ts : new Date().toISOString();
writeFileSync(ledgerPath, JSON.stringify(ledger, null, 1) + "\n");
console.log("listening.json: +" + added + " (" + ledger.tracks.length + " total)");
