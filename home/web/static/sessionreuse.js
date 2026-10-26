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
// The wrapped keys are ciphertext (each opens only under its passkey's PRF,
// or — a device wrap — only under this browser's own non-extractable key),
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

// 🤖 liveToken finds a signed-in home session for this browser: this tab's
// token first, else the stay-signed-in token home.js persists (localStorage
// home_session + home_session_expires, still inside its 30 days). A token
// alone never unlocks anything — enroll.js pairs it with this browser's
// device key (devicekey.js), or falls back to the ceremony — and it's
// validated against the server before any use. "" when there's none.
export function liveToken(sessionStore, localStore, now = Date.now()) {
  try {
    const tab = (sessionStore && sessionStore.getItem("home_token")) || "";
    if (tab) return tab;
  } catch { /* fall through to the persisted session */ }
  try {
    const exp = Number((localStore && localStore.getItem("home_session_expires")) || "");
    const s = JSON.parse((localStore && localStore.getItem("home_session")) || "null");
    return s && typeof s.token === "string" && s.token && exp > now ? s.token : "";
  } catch {
    return "";
  }
}

// 🤖 The "removed" signal (home/devicesessions.go): when this browser has
// been removed from "Your devices", home answers its next call with a 401
// carrying X-Eleven-Session: removed. Every page registers what to do
// (forget the device key, the DEK, the session); checkRemoved runs on every
// home response backup-core.js sees and throws a `removed` error so no
// caller mistakes it for a flaky network.
let removedHandler = null;
export function onSessionRemoved(fn) { removedHandler = fn; }

export function isRemovedResponse(res) {
  return !!res && res.status === 401 && !!res.headers && res.headers.get("X-Eleven-Session") === "removed";
}

export function checkRemoved(res) {
  if (!isRemovedResponse(res)) return;
  try { if (removedHandler) removedHandler(); } catch { /* the throw below still stops the caller */ }
  const err = new Error("This browser was removed from your Eleven account.");
  err.removed = true;
  throw err;
}

// 🤖 forgetRemovedSession: this browser was removed from "Your devices"
// (home/devicesessions.go answered "removed"). Every page that holds a home
// session forgets it — the tab's token and DEK, the stay-signed-in token,
// any parked first-vault keys — and leaves a one-shot note so the home page
// can say what happened the next time it opens. (The device key itself is
// IndexedDB: devicekey.js forgetDevice.) Pure over the two stores.
export const REMOVED_NOTE_KEY = "home_removed_note";

export function forgetRemovedSession(sessionStore, localStore) {
  for (const k of ["home_token", "home_dek", "home_cred", "home_bound", PENDING_KEYS_KEY]) {
    try { sessionStore && sessionStore.removeItem(k); } catch { /* nothing stored */ }
  }
  for (const k of ["home_session", "home_session_expires"]) {
    try { localStore && localStore.removeItem(k); } catch { /* nothing stored */ }
  }
  try { localStore && localStore.setItem(REMOVED_NOTE_KEY, "1"); } catch { /* the note just doesn't show */ }
}
