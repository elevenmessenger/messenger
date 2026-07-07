// Pure helpers for the saved-spaces list — framework-free and side-effect-free,
// so they're unit-testable in Node (home/test/serverlist.test.mjs) without a DOM.
//
// The backup blob's `servers` array is the master order; each entry is
// { url, name?, starred? }. Rendering partitions it into a **Starred** list and
// the rest, each keeping its own relative array order — so the two lists sort
// independently (reordering one never disturbs the other). This is the contract
// the native apps read too: starred spaces populate the rail, the rest live
// behind a "more" affordance.

// partitionServers splits into { starred, others }, each in array order.
export function partitionServers(servers) {
  const starred = [];
  const others = [];
  for (const s of servers || []) (s.starred ? starred : others).push(s);
  return { starred, others };
}

// toggleStar returns a NEW servers array with the entry's starred flag flipped
// (added as `starred: true`, or removed entirely so an unstarred entry carries no
// flag). Unknown urls pass through unchanged.
export function toggleStar(servers, url) {
  return (servers || []).map((s) => {
    if (s.url !== url) return s;
    if (s.starred) {
      const { starred, ...rest } = s;
      return rest;
    }
    return { ...s, starred: true };
  });
}

// orderServers returns a NEW servers array reordered to match `orderedUrls` (the
// full top-to-bottom display order across both lists — what a drag leaves behind).
// Entries whose url isn't listed keep their relative order at the end (defensive);
// unknown urls are ignored. Entry objects (with their `starred`) are preserved.
export function orderServers(servers, orderedUrls) {
  const byUrl = new Map((servers || []).map((s) => [s.url, s]));
  const out = [];
  for (const url of orderedUrls) {
    const s = byUrl.get(url);
    if (s) {
      out.push(s);
      byUrl.delete(url);
    }
  }
  for (const s of servers || []) if (byUrl.has(s.url)) out.push(s);
  return out;
}

// moveInGroup returns a NEW servers array with the entry at `url` swapped with its
// nearest **same-group** (same starred-ness) neighbour in direction `dir`
// (-1 = up, +1 = down), skipping over entries from the other group. Returns the
// array unchanged if there's no such neighbour (already at an end of its list).
// Used by the keyboard reorder fallback (↑/↓ on a focused drag handle).
export function moveInGroup(servers, url, dir) {
  const arr = (servers || []).slice();
  const i = arr.findIndex((s) => s.url === url);
  if (i < 0) return arr;
  const group = !!arr[i].starred;
  let j = i + dir;
  while (j >= 0 && j < arr.length && !!arr[j].starred !== group) j += dir;
  if (j < 0 || j >= arr.length) return arr;
  [arr[i], arr[j]] = [arr[j], arr[i]];
  return arr;
}
