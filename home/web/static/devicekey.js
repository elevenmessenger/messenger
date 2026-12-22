// 🤖 The device-held key — rung 1 of the recovery ladder for the web
// (docs/accounts-and-recovery.md § What recovery restores). Signing in with
// Apple/Google/Microsoft/GitHub/email proves WHO you are; a device you
// already use holds the KEY. A passkey is an optional extra way to unlock,
// never a requirement.
//
// Each browser holds one ECDH P-256 keypair on the home origin. The private
// half is a NON-EXTRACTABLE CryptoKey persisted in IndexedDB — script can
// derive with it, never read it out. The vault's DEK itself is never
// persisted: the blob's cleartext keys map gains an entry
//
//     "device/<id>": base64url( ephPub(65) || iv(12) || AES-GCM(k, rawDEK) )
//     k = HKDF-SHA256(ECDH(eph, devicePub), salt = "", info = "lchat-thread-wrap")
//
// — the messenger's existing ECIES thread-key wrap (crypto.js
// wrapToPublicKey), not new crypto. <id> is 16 random bytes, base64url (22
// chars). "device/" can never collide with a passkey entry: credential ids
// are base64url and base64url has no "/". The device's human label and
// public key ride INSIDE the encrypted vault object (obj.devices[<id>] =
// { label, pub, added }), never in the clear header — the server can't read
// which browsers a person uses, or even learn a device's public key.
//
// The trade, stated plainly (and in the doc): a cold open now lands UNLOCKED
// on a device that has been set up, like the native apps' keychain-held DEK.
// A stolen, unlocked browser profile plus its persisted sign-in therefore
// yields the vault — the previous web rule ("a stolen disk yields
// membership, never plaintext") is deliberately relaxed to the native one.
// Signing out deletes the key and removes its wrap.
//
// One defence beyond the ECIES itself: a device only trusts a DEK it has
// seen arrive legitimately. Anyone who knows a device's public key could
// wrap a DEK of THEIR choosing to it; a compromised server that also swapped
// in a vault sealed under that DEK would have the device save new spaces
// under a key the server knows. So the device keeps a short list of DEK
// check values (a hash of the DEK under a fixed label — standard key check
// value, reveals nothing usable) from every legitimate arrival: one it
// created, one a passkey unlocked, one an approved hand-over delivered.
// A device wrap that unwraps to an unlisted DEK is refused and the vault
// stays sealed. (The pub also never leaves the encrypted vault — two walls.)
//
// Pure helpers first (Node-tested: home/test/devicekey.test.mjs), then the
// WebCrypto wraps (also Node-tested), then IndexedDB (browser-only).

// Relative on purpose (the served path is /static/, same directory) so Node
// tests can import this module directly.
import { bytesToB64url, b64urlToBytes, wrapToPublicKey, unwrapWithPrivateKey } from "./crypto.js";

export const DEVICE_PREFIX = "device/";
// A generous ceiling on device wraps per vault. Each costs ~200 header bytes;
// the home server's blob cap leaves room for this many plus a handful of
// passkeys. At the cap a new browser simply isn't added (the devices list
// says so) — never an old one silently evicted.
export const MAX_DEVICE_WRAPS = 20;
const ID_RE = /^[A-Za-z0-9_-]{22}$/;
const CRED_RE = /^[A-Za-z0-9_-]+$/;

export function validDeviceId(id) {
  return typeof id === "string" && ID_RE.test(id);
}

export function deviceKeyName(id) {
  if (!validDeviceId(id)) throw new Error("bad device id");
  return DEVICE_PREFIX + id;
}

// keyEntryKind classifies a keys-map name: "device" (ours, above),
// "passkey" (a bare base64url credential id — the original format), or
// "unknown" (a future kind). Readers skip what they can't use; WRITERS MUST
// ROUND-TRIP EVERY ENTRY THEY DON'T OWN — that's the forward-compat rule
// the vector file pins across web and native.
export function keyEntryKind(name) {
  if (typeof name !== "string" || !name) return "unknown";
  if (name.startsWith(DEVICE_PREFIX)) return validDeviceId(name.slice(DEVICE_PREFIX.length)) ? "device" : "unknown";
  return CRED_RE.test(name) ? "passkey" : "unknown";
}

export function deviceIdOf(name) {
  return keyEntryKind(name) === "device" ? name.slice(DEVICE_PREFIX.length) : "";
}

export function newDeviceId() {
  return bytesToB64url(crypto.getRandomValues(new Uint8Array(16)));
}

// deviceLabel names this browser for the devices list — "Safari on Mac",
// "Chrome on Windows". Only ever stored encrypted. iPadOS reports itself as a
// Mac; touch points tell them apart.
export function deviceLabel(ua, { maxTouchPoints = 0 } = {}) {
  ua = ua || "";
  const browser =
    /Edg\//.test(ua) ? "Edge" :
    /OPR\//.test(ua) ? "Opera" :
    /Firefox\//.test(ua) || /FxiOS\//.test(ua) ? "Firefox" :
    /CriOS\//.test(ua) || (/Chrome\//.test(ua) && !/Chromium\//.test(ua)) ? "Chrome" :
    /Safari\//.test(ua) ? "Safari" : "";
  const os =
    /iPhone/.test(ua) ? "iPhone" :
    /iPad/.test(ua) ? "iPad" :
    /Macintosh|Mac OS X/.test(ua) ? (maxTouchPoints > 1 ? "iPad" : "Mac") :
    /Android/.test(ua) ? "Android" :
    /CrOS/.test(ua) ? "Chromebook" :
    /Windows/.test(ua) ? "Windows" :
    /Linux/.test(ua) ? "Linux" : "";
  if (browser && os) return browser + " on " + os;
  return browser || (os ? "A browser on " + os : "A browser");
}

// unlockCount counts the keys-map entries that can open the vault (devices +
// passkeys; unknown kinds counted too — they may be a newer build's way in).
// livePasskeys, when known (the account's passkey anchor ids), drops passkey
// wraps whose credential is gone: removing a passkey in Sign-in options
// deletes the credential, and its leftover wrap can never open anything
// again. Counting it would let the sole-unlock guards (sign-out, Your
// devices) believe a second way in exists when it doesn't. null = unknown
// (listing not loaded) — count every entry, the pre-anchors behaviour.
export function unlockCount(keys, livePasskeys = null) {
  const live = livePasskeys ? new Set(livePasskeys) : null;
  return Object.keys(keys || {})
    .filter((k) => !live || keyEntryKind(k) !== "passkey" || live.has(k)).length;
}

// 🤖 hasWayInBeyondDevices: can anything other than a browser or app key
// open the vault — a phrase, a passkey that still exists, or a kind this
// build doesn't know? Device keys alone are fragile: Safari clears a site's
// storage after 7 idle days, and a wiped or lost device takes its key with
// it, so a list held only by device keys is one bad week from locked for
// good. Sign-out and the "make a phrase" nudge key off this, not off
// unlockCount, because another device's wrap may already be dead.
export function hasWayInBeyondDevices(keys, livePasskeys = null) {
  const live = livePasskeys ? new Set(livePasskeys) : null;
  return Object.keys(keys || {}).some((k) => {
    const kind = keyEntryKind(k);
    if (kind === "device") return false;
    if (kind === "passkey") return !live || live.has(k);
    return true;
  });
}

// strandsVault: would deleting the wrap named `name` leave a keys map that
// nothing can open? (The guard before removing a passkey in Sign-in options —
// the server only refuses removing the last way to SIGN IN, not the last way
// to UNLOCK.) A name that isn't in the map strands nothing.
export function strandsVault(keys, name, livePasskeys = null) {
  if (!keys || !(name in keys)) return false;
  const rest = { ...keys };
  delete rest[name];
  const live = livePasskeys ? livePasskeys.filter((x) => x !== name) : null;
  return unlockCount(rest, live) === 0;
}

export function deviceWrapCount(keys) {
  return Object.keys(keys || {}).filter((k) => keyEntryKind(k) === "device").length;
}

// listUnlockDevices is the "devices that can unlock" list: the keys map is
// the source of truth (a device with a wrap CAN unlock, whatever the
// metadata says); obj.devices only supplies labels. Oldest first; the
// current browser is flagged so the list can say "This browser".
export function listUnlockDevices(obj, keys, currentId = "") {
  const meta = (obj && obj.devices) || {};
  const out = [];
  for (const name of Object.keys(keys || {})) {
    const id = deviceIdOf(name);
    if (!id) continue;
    const m = meta[id] || {};
    out.push({
      id,
      label: typeof m.label === "string" && m.label ? m.label : "A browser",
      added: typeof m.added === "number" ? m.added : 0,
      current: id === currentId,
    });
  }
  return out.sort((a, b) => a.added - b.added || (a.id < b.id ? -1 : 1));
}

// pruneDeviceMeta drops obj.devices rows whose wrap is gone (removed from
// another device, or at sign-out without the DEK to tidy up). Returns a new
// obj; `devices` disappears entirely when empty (like `methods`).
export function pruneDeviceMeta(obj, keys) {
  const devices = {};
  for (const [id, m] of Object.entries((obj && obj.devices) || {})) {
    if (validDeviceId(id) && keys && keys[DEVICE_PREFIX + id]) devices[id] = m;
  }
  const out = { ...obj };
  if (Object.keys(devices).length) out.devices = devices; else delete out.devices;
  return out;
}

// mergeDeviceMeta: the save-race merge (home.js saveVault) — the other
// writer's rows, ours overlaid, then pruned against the keys the merged
// vault will actually carry.
export function mergeDeviceMeta(theirs, ours, keys) {
  const devices = { ...((theirs && theirs.devices) || {}), ...((ours && ours.devices) || {}) };
  return pruneDeviceMeta({ devices }, keys).devices;
}

// withDeviceWrap / withoutDevice are the vault edits, as pure functions over
// { obj, keys } (never mutating their input).
export function withDeviceWrap({ obj, keys }, { id, label, pub, added }, wrap) {
  return {
    obj: { ...obj, devices: { ...((obj && obj.devices) || {}), [id]: { label, pub, added } } },
    keys: { ...keys, [deviceKeyName(id)]: wrap },
  };
}

export function withoutDevice({ obj, keys }, id) {
  const k = { ...keys };
  delete k[DEVICE_PREFIX + id];
  return { obj: pruneDeviceMeta(obj || {}, k), keys: k };
}

// ---- the wraps (WebCrypto) ------------------------------------------------------

export async function wrapDEKForDevice(dek, devicePubB64) {
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", dek));
  return wrapToPublicKey(bytesToB64url(raw), devicePubB64);
}

// unwrapDEKForDevice returns the DEK as an extractable AES-GCM CryptoKey
// (extractable like every other DEK here: it's re-wrapped per device and
// cached for the tab). Throws when the wrap isn't for this key.
export async function unwrapDEKForDevice(wrap, devicePriv) {
  const raw = await unwrapWithPrivateKey(wrap, devicePriv);
  if (raw.length !== 32) throw new Error("not a vault key");
  return crypto.subtle.importKey("raw", raw, "AES-GCM", true, ["encrypt", "decrypt"]);
}

// dekCheck is the DEK's key check value: SHA-256("eleven-home-dek-check-v1"
// || rawDEK), first 16 bytes, base64url. One-way; identifies, never unlocks.
export async function dekCheck(dek) {
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", dek));
  const label = new TextEncoder().encode("eleven-home-dek-check-v1");
  const buf = new Uint8Array(label.length + raw.length);
  buf.set(label, 0);
  buf.set(raw, label.length);
  const h = new Uint8Array(await crypto.subtle.digest("SHA-256", buf));
  return bytesToB64url(h.slice(0, 16));
}

// A device remembers at most this many DEK checks (normally one account's;
// a browser switched between accounts keeps a few).
export const MAX_CHECKS = 4;

export function withCheck(checks, check) {
  const rest = (checks || []).filter((c) => c !== check);
  return [check, ...rest].slice(0, MAX_CHECKS);
}

export async function generateDeviceKeypair() {
  // extractable=false: the PRIVATE key can never be exported. (Public keys
  // are always exportable — that's what we wrap to.)
  const kp = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, false, ["deriveBits"]);
  const pub = bytesToB64url(new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey)));
  return { priv: kp.privateKey, pub };
}

// ---- IndexedDB (browser-only) -------------------------------------------------------
//
// One record per browser, key "this", in its own database (home-device) so
// nothing else on the origin shares its lifecycle:
//   { id, priv: CryptoKey (non-extractable), pub, label, created, checks: [] }
// Everything here fails soft to null/false: a browser without IndexedDB (or
// with it blocked) just behaves like before — the passkey still unlocks.

const DB = "home-device";
const STORE = "device";
const KEY = "this";

function openDB() {
  return new Promise((resolve, reject) => {
    if (typeof indexedDB === "undefined") { reject(new Error("no indexedDB")); return; }
    const req = indexedDB.open(DB, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(STORE);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function tx(mode, fn) {
  return openDB().then((db) => new Promise((resolve, reject) => {
    const t = db.transaction(STORE, mode);
    const out = fn(t.objectStore(STORE));
    t.oncomplete = () => { db.close(); resolve(out && "result" in out ? out.result : undefined); };
    t.onerror = () => { db.close(); reject(t.error); };
    t.onabort = () => { db.close(); reject(t.error); };
  }));
}

export async function loadDevice() {
  try {
    const rec = await tx("readonly", (s) => s.get(KEY));
    return rec && validDeviceId(rec.id) && rec.priv && rec.pub ? rec : null;
  } catch { return null; }
}

async function putDevice(rec) {
  await tx("readwrite", (s) => s.put(rec, KEY));
  return rec;
}

// ensureDevice returns this browser's record, minting one on first use.
// null when IndexedDB is unavailable.
export async function ensureDevice() {
  const have = await loadDevice();
  if (have) return have;
  try {
    const { priv, pub } = await generateDeviceKeypair();
    const rec = {
      id: newDeviceId(),
      priv,
      pub,
      label: deviceLabel(navigator.userAgent, { maxTouchPoints: navigator.maxTouchPoints || 0 }),
      created: Date.now(),
      checks: [],
    };
    await putDevice(rec);
    askToKeepStorage();
    // Read back: a private-mode browser may accept the put and still refuse
    // to keep a CryptoKey — only a record we can load counts.
    return await loadDevice();
  } catch { return null; }
}

// askToKeepStorage asks the browser not to clear this origin's storage on
// its own. The device key can be the ONLY thing that opens a person's saved
// spaces (a fresh Apple/Google/email account has no passkey), and browsers
// evict unpersisted storage: Safari clears script-written storage for a site
// that hasn't been interacted with in 7 days, which a joiner who only ever
// passes through home on the way to their space easily hits. Best effort and
// silent in Chrome/Edge/Safari; Firefox may show its own permission prompt.
export function askToKeepStorage() {
  try {
    const st = globalThis.navigator && navigator.storage;
    if (!st || !st.persist) return;
    st.persisted().then((p) => p || st.persist()).catch(() => { /* still works, just evictable */ });
  } catch { /* no StorageManager */ }
}

// trustDEK records a DEK this device received legitimately (created it, a
// passkey unlocked it, an approved hand-over delivered it).
export async function trustDEK(rec, dek) {
  if (!rec) return;
  try {
    const cur = (await loadDevice()) || rec;
    if (cur.id !== rec.id) return; // replaced meanwhile (sign-out + back in)
    cur.checks = withCheck(cur.checks, await dekCheck(dek));
    await putDevice(cur);
    rec.checks = cur.checks;
  } catch { /* the next legitimate unlock records it */ }
}

export async function trustsDEK(rec, dek) {
  return !!(rec && (rec.checks || []).includes(await dekCheck(dek)));
}

// forgetDevice deletes this browser's key (sign-out). Best effort.
export async function forgetDevice() {
  try { await tx("readwrite", (s) => s.delete(KEY)); } catch { /* nothing stored */ }
}

// deviceEntryOf returns this device's wrap from a keys map, or "".
export function deviceEntryOf(keys, rec) {
  return (rec && keys && keys[DEVICE_PREFIX + rec.id]) || "";
}

// openWithDevice tries to unlock a fetched envelope's keys with this
// browser's key: null when there's no wrap for it, it doesn't unwrap, or it
// unwraps to a DEK this device never saw arrive legitimately (see header).
export async function unlockWithDevice(keys, rec) {
  const wrap = deviceEntryOf(keys, rec);
  if (!wrap) return null;
  try {
    const dek = await unwrapDEKForDevice(wrap, rec.priv);
    return (await trustsDEK(rec, dek)) ? dek : null;
  } catch { return null; }
}

// ---- 🤖 removal that sticks (docs/accounts-and-recovery.md § Removing a device) ----
//
// Removing a device in "Your devices" (1) drops its wrap and records an
// encrypted tombstone inside the vault, obj.removedDevices[<id>] = <epoch
// ms>, and (2) signs it out of home (home/devicesessions.go). The tombstone
// is what stops a device that still holds the DEK (a native's keychain, a
// tab's session) from quietly adding its wrap straight back: an AUTOMATIC
// re-add (a cold open, a cached session) sees it and signs this device out
// instead; only an EXPLICIT unlock — a person approving it from another
// device, or a key in a password manager — clears it and re-adds.
//
// A tombstone is in force while it's at least as new as the device's own
// `added` (the same newer-wins rule as a removed space's tombstone): a
// re-add stamps a fresh `added`, so a merge that drags an old tombstone
// back in can't undo it. Like every other object field, writers that don't
// know it round-trip it. Pinned by home/test/device-removal.vectors.json
// (read here and by LChatCore's DeviceRemovalVectorTests).

export const MAX_TOMBSTONES = 20;

function tombstones(obj) {
  const t = obj && obj.removedDevices;
  return t && typeof t === "object" && !Array.isArray(t) ? t : {};
}

// isTombstoned: has this device id been removed (and not re-added since)?
export function isTombstoned(obj, id) {
  const ts = tombstones(obj)[id];
  if (typeof ts !== "number" || !(ts > 0)) return false;
  const m = obj && obj.devices && obj.devices[id];
  const added = m && typeof m.added === "number" ? m.added : 0;
  return ts >= added;
}

// capTombstones keeps the newest MAX_TOMBSTONES valid entries.
export function capTombstones(map) {
  const rows = Object.entries(map || {})
    .filter(([id, ts]) => validDeviceId(id) && typeof ts === "number" && ts > 0)
    .sort((a, b) => b[1] - a[1] || (a[0] < b[0] ? -1 : 1))
    .slice(0, MAX_TOMBSTONES);
  return Object.fromEntries(rows);
}

function withTombstones(obj, map) {
  const out = { ...obj };
  const capped = capTombstones(map);
  if (Object.keys(capped).length) out.removedDevices = capped; else delete out.removedDevices;
  return out;
}

// withRemovedDevice: the removal edit — the wrap and label go, a tombstone
// stays. Pure, never mutating its input.
export function withRemovedDevice({ obj, keys }, id, now) {
  const k = { ...keys };
  delete k[DEVICE_PREFIX + id];
  const pruned = pruneDeviceMeta(obj || {}, k);
  return { obj: withTombstones(pruned, { ...tombstones(obj), [id]: now }), keys: k };
}

// withoutTombstone: an explicit unlock clears this device's tombstone (the
// caller then re-adds its wrap with a fresh `added`).
export function withoutTombstone(obj, id) {
  const t = { ...tombstones(obj) };
  delete t[id];
  return withTombstones(obj || {}, t);
}

// mergeTombstones: the save-race union, newest per id.
export function mergeTombstones(theirs, ours) {
  const out = { ...tombstones(theirs) };
  for (const [id, ts] of Object.entries(tombstones(ours))) {
    if (!(out[id] >= ts)) out[id] = ts;
  }
  return capTombstones(out);
}

// reconcileTombstones applies a merged vault's tombstones: a tombstoned
// device's wrap and label never ride back in through a merge, and a
// tombstone that a newer re-add has outlived is dropped.
export function reconcileTombstones({ obj, keys }) {
  const t = {};
  const k = { ...keys };
  for (const [id, ts] of Object.entries(tombstones(obj))) {
    if (!isTombstoned(obj, id)) continue; // re-added since — the tombstone is spent
    t[id] = ts;
    delete k[DEVICE_PREFIX + id];
  }
  return { obj: withTombstones(pruneDeviceMeta(obj || {}, k), t), keys: k };
}

// ---- the device-session derivation (home/devicesessions.go) ----------------------
//
//   revokeKey = SHA-256("eleven-home-device-revoke-v1" ‖ rawDEK ‖ utf8(deviceId))
//   tag       = SHA-256("eleven-home-device-tag-v1" ‖ revokeKey)
//
// A device binds its home session to `tag`; whoever removes it (holding the
// same DEK) presents `revokeKey`, which home hashes to the tag. Neither
// reveals the DEK or the device id.

async function sha256Of(...parts) {
  const len = parts.reduce((n, p) => n + p.length, 0);
  const buf = new Uint8Array(len);
  let o = 0;
  for (const p of parts) { buf.set(p, o); o += p.length; }
  return new Uint8Array(await crypto.subtle.digest("SHA-256", buf));
}

export async function deviceRevokeKey(dek, id) {
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", dek));
  const enc = new TextEncoder();
  return bytesToB64url(await sha256Of(enc.encode("eleven-home-device-revoke-v1"), raw, enc.encode(id)));
}

export async function deviceSessionTag(revokeKeyB64) {
  return bytesToB64url(await sha256Of(new TextEncoder().encode("eleven-home-device-tag-v1"), b64urlToBytes(revokeKeyB64)));
}

