#!/usr/bin/env node
// 🤖 Accrues a contributor's session music log into the public music
// ledger (web/status/music*.json — the "what was playing while it was
// built" companion to the carbon/prompt ledgers; page: music.html).
//
//   node tools/music-ledger.mjs <session.tsv> [--listener "Full Name"]
//
// The input TSV is written by a session's Apple Music logger, one row per
// track change:
//   ISO time \t track \t artist \t album [\t kind \t context \t shuffle \t stream]
// (the four signal columns are optional — legacy rows default to a streamed
// catalog track with no queue context).
//
// The ledger is SHARDED BY MONTH so it never outgrows a fetch:
//   music.json            — the index: { updated_at, months[], totals{} }
//   music-YYYY-MM.json    — one shard: { month, albums{}, tracks[] }
// Album art lives once per album in the shard's albums map (keyed by
// album_id, else by "track — artist"), as a data URI — the status pages
// allow NO external hosts (same rule as contributor avatars).
//
// Accrual rules, mirrored by the page and the contract test:
// - A track counts only if it held ≥60s before the next change (skips never
//   publish); the final row of a still-running session is kept.
// - Rows merge by (ts, track) — re-runs and multiple sessions never
//   double-count; each shard stays sorted oldest-first.
// - Apple ids for the song.link/album.link links come from the iTunes Search
//   API, resolved once per song across the whole ledger.
// - Listener names use the ssh-operators.json naming (public already).
import { readFileSync, writeFileSync } from "node:fs";

const args = process.argv.slice(2);
const li = args.indexOf("--listener");
const LISTENER = li >= 0 ? args[li + 1] : "Paul Campbell";
const tsvPath = args.find((a) => a.endsWith(".tsv"));
if (!tsvPath) {
  console.error("usage: node tools/music-ledger.mjs <session.tsv> [--listener \"Full Name\"]");
  process.exit(1);
}
const statusDir = new URL("../web/status/", import.meta.url);
const indexPath = new URL("music.json", statusDir);
const shardPath = (m) => new URL("music-" + m + ".json", statusDir);

const MIN_MS = 60_000;
let rows = readFileSync(tsvPath, "utf8").trim().split("\n").filter(Boolean)
  .map((l) => l.split("\t"))
  .filter((c) => c.length >= 4)
  .map(([ts, track, artist, album, kind = "URL track", context = "-", shuffle = "false", stream = "-"]) =>
    ({ ts, track, artist, album, kind, context, shuffle: shuffle === "true", stream }));
rows = rows.filter((r, i) => !rows[i + 1] || new Date(rows[i + 1].ts) - new Date(r.ts) >= MIN_MS)
  .filter((r, i, a) => i === 0 || !(r.track === a[i - 1].track && r.artist === a[i - 1].artist));

// What Music admits about how a track was chosen — just the raw signals:
// `queued` (playing from a playlist/library queue), `radio` (a stream), and
// `shuffle`. A bare catalog stream carries none: Music can't distinguish a
// direct pick from autoplay, so the ledger shows nothing rather than guess.
const signalsOf = (r) => {
  const s = [];
  if (r.stream !== "-") s.push("radio");
  else if (r.context !== "-") s.push("queued");
  if (r.shuffle) s.push("shuffle");
  return s;
};
const sourceOf = (r) =>
  r.kind === "file track" ? "local file" : r.kind === "shared track" ? "library" : "Apple Music";
const artKey = (t) => t.album_id != null ? String(t.album_id) : t.track + " — " + t.artist;

let index = { updated_at: "", months: [], totals: {} };
try { index = JSON.parse(readFileSync(indexPath, "utf8")); } catch { /* first accrual */ }

const shards = new Map(); // month → shard object (loaded lazily, all written at the end)
const loadShard = (m) => {
  if (!shards.has(m)) {
    try { shards.set(m, JSON.parse(readFileSync(shardPath(m), "utf8"))); }
    catch { shards.set(m, { month: m, albums: {}, tracks: [] }); }
  }
  return shards.get(m);
};
for (const m of index.months) loadShard(m); // ids + totals need the full ledger

// One id/art resolution per song across the whole ledger.
const known = new Map();
for (const [, s] of shards) {
  for (const t of s.tracks) {
    known.set(t.track + " — " + t.artist,
      { song_id: t.song_id, album_id: t.album_id, art: s.albums[artKey(t)] ?? null });
  }
}

let added = 0;
for (const r of rows) {
  const iso = new Date(r.ts).toISOString();
  const month = iso.slice(0, 7);
  const shard = loadShard(month);
  if (shard.tracks.some((t) => t.ts === iso && t.track === r.track)) continue;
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
    known.set(key, hit);
  }
  const t = {
    ts: iso, track: r.track, artist: r.artist, album: r.album,
    listener: LISTENER, source: sourceOf(r), signals: signalsOf(r),
    song_id: hit.song_id, album_id: hit.album_id,
  };
  if (hit.art && !(artKey(t) in shard.albums)) shard.albums[artKey(t)] = hit.art;
  shard.tracks.push(t);
  added++;
}

// Write every touched shard sorted, then rebuild the index from all shards.
const artists = new Set(), albums = new Set(), listeners = new Set();
let total = 0, newest = "";
for (const [m, s] of shards) {
  s.tracks.sort((a, b) => a.ts.localeCompare(b.ts));
  writeFileSync(shardPath(m), JSON.stringify(s, null, 1) + "\n");
  total += s.tracks.length;
  for (const t of s.tracks) {
    artists.add(t.artist); albums.add(t.album); listeners.add(t.listener);
    if (t.ts > newest) newest = t.ts;
  }
}
index.months = [...shards.keys()].sort().reverse(); // newest month first
index.totals = { tracks: total, artists: artists.size, albums: albums.size, listeners: listeners.size };
index.updated_at = newest || new Date().toISOString();
writeFileSync(indexPath, JSON.stringify(index, null, 1) + "\n");
console.log("music ledger: +" + added + " (" + total + " total across " + index.months.length + " month(s))");
