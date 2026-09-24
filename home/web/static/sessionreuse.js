// The enrolment live-session fast path's DECISION, pure and dependency-free
// so it's unit-testable in Node (#1378; the harness style of serverlist.js).
// A candidate exists only when both halves of a live home session are present
// in the given store — the link token AND the tab-scoped DEK (home.js
// § session state; the DEK never outlives the tab by design). The caller
// (enroll.js trySessionReuse) still validates both against the server — fetch
// the blob, unseal it — before trusting them; this only decides whether
// there's anything to try instead of a fresh passkey ceremony.
export function reuseCandidate(store) {
  try {
    const token = (store && store.getItem("home_token")) || "";
    const dek = (store && store.getItem("home_dek")) || "";
    return token && dek ? { token, dek } : null;
  } catch {
    return null; // storage unavailable (private mode) — ceremony it is
  }
}

// 🤖 PENDING_KEYS_KEY: a vault key home made moments ago but hasn't written a
// list under yet — a fresh account's first key (the sign-in-first join's key
// step, or a brand-new passkey). Home deliberately writes no EMPTY list (an
// empty blob would pass the server's "has a space" creation gate), so the
// enrolment that follows would find nothing to reuse and fall back to a full
// ceremony card mid-join. Parking the wrapped keys lets it write the FIRST
// list itself, under exactly those keys — silently.
//
// The wrapped keys are ciphertext (each opens only under its passkey's PRF),
// and the DEK they wrap already sits beside them in this tab's
// sessionStorage; the record is pinned to that DEK so a stale park from an
// earlier sign-in in this tab can never seal a list under the wrong keys.
export const PENDING_KEYS_KEY = "home_pending_keys";

export function pendingKeysRecord(dek, keys) {
  return JSON.stringify({ v: 1, dek, keys });
}

// pendingKeysFor: the parked wrapped-key map when it belongs to this DEK and
// is well-formed (1–8 string→string entries), else null.
export function pendingKeysFor(store, dek) {
  let rec = null;
  try { rec = JSON.parse((store && store.getItem(PENDING_KEYS_KEY)) || "null"); } catch { return null; }
  if (!rec || rec.v !== 1 || !dek || rec.dek !== dek) return null;
  const k = rec.keys;
  if (!k || typeof k !== "object" || Array.isArray(k)) return null;
  const entries = Object.entries(k);
  if (entries.length < 1 || entries.length > 8) return null;
  if (!entries.every(([id, w]) => typeof id === "string" && id && typeof w === "string" && w)) return null;
  return Object.fromEntries(entries);
}
