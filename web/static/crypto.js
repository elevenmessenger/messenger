// 🤖 Browser-side crypto — Eleven's crypto.js trimmed to what Jelly needs.
// The team keypair is ECDH P-256; the private key rides sign-in/invite link
// #fragments and lives in localStorage — it is never sent to the server, which
// stores only the public half and the sealed blobs. Wire format for sealed
// content matches the server's crypto.go: base64url( ephPub(65) || iv(12) ||
// AES-256-GCM ciphertext ), key = HKDF-SHA256(ECDH x-coordinate, info
// "jelly-seal").

export function b64urlToBytes(s) {
  s = s.replace(/-/g, "+").replace(/_/g, "/");
  while (s.length % 4) s += "=";
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function bytesToB64url(bytes) {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

const EC = { name: "ECDH", namedCurve: "P-256" };
const SEAL_INFO = "jelly-seal"; // must match crypto.go's sealInfo

// generateTeamKeypair — run in the first owner's browser at /setup. Returns
// { publicKey (raw point, base64url), privateKey (pkcs8, base64url) }.
export async function generateTeamKeypair() {
  const kp = await crypto.subtle.generateKey(EC, true, ["deriveBits"]);
  const pub = new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey));
  const priv = new Uint8Array(await crypto.subtle.exportKey("pkcs8", kp.privateKey));
  return { publicKey: bytesToB64url(pub), privateKey: bytesToB64url(priv) };
}

// Derive the AES-GCM key for one ECDH pair (ephemeral × team key).
async function eciesKey(privKey, pubKey) {
  const bits = await crypto.subtle.deriveBits({ name: "ECDH", public: pubKey }, privKey, 256);
  const ikm = await crypto.subtle.importKey("raw", bits, "HKDF", false, ["deriveKey"]);
  return crypto.subtle.deriveKey(
    { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: new TextEncoder().encode(SEAL_INFO) },
    ikm, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]
  );
}

// sealForPub seals a JSON-serialisable value to the team public key — used
// for comments and outbound copies so they reach the server already opaque.
export async function sealForPub(teamPubB64, obj) {
  const pub = await crypto.subtle.importKey("raw", b64urlToBytes(teamPubB64), EC, false, []);
  const eph = await crypto.subtle.generateKey(EC, true, ["deriveBits"]);
  const aes = await eciesKey(eph.privateKey, pub);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const pt = new TextEncoder().encode(JSON.stringify(obj));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, aes, pt));
  const ephPub = new Uint8Array(await crypto.subtle.exportKey("raw", eph.publicKey));
  const out = new Uint8Array(ephPub.length + iv.length + ct.length);
  out.set(ephPub, 0);
  out.set(iv, ephPub.length);
  out.set(ct, ephPub.length + iv.length);
  return bytesToB64url(out);
}

// sealBytesForPub seals raw bytes (avatar images) to the team public key —
// same wire shape as sealForPub, payload bytes instead of JSON.
export async function sealBytesForPub(teamPubB64, bytes) {
  const pub = await crypto.subtle.importKey("raw", b64urlToBytes(teamPubB64), EC, false, []);
  const eph = await crypto.subtle.generateKey(EC, true, ["deriveBits"]);
  const aes = await eciesKey(eph.privateKey, pub);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, aes, bytes));
  const ephPub = new Uint8Array(await crypto.subtle.exportKey("raw", eph.publicKey));
  const out = new Uint8Array(ephPub.length + iv.length + ct.length);
  out.set(ephPub, 0);
  out.set(iv, ephPub.length);
  out.set(ct, ephPub.length + iv.length);
  return out;
}

async function openAes(privKeyB64, buf) {
  const ephPub = await crypto.subtle.importKey("raw", buf.slice(0, 65), EC, false, []);
  const priv = await crypto.subtle.importKey("pkcs8", b64urlToBytes(privKeyB64), EC, false, ["deriveBits"]);
  const aes = await eciesKey(priv, ephPub);
  const iv = buf.slice(65, 77);
  const ct = buf.slice(77);
  return crypto.subtle.decrypt({ name: "AES-GCM", iv }, aes, ct);
}

// openSealed opens any sealed blob (subjects, previews, messages, comments,
// contact names) with the team private key, returning the JSON value.
export async function openSealed(privKeyB64, sealedB64) {
  const pt = await openAes(privKeyB64, b64urlToBytes(sealedB64));
  return JSON.parse(new TextDecoder().decode(pt));
}

// openSealedBytes opens sealed attachment bytes (raw, not base64).
export async function openSealedBytes(privKeyB64, bytes) {
  return new Uint8Array(await openAes(privKeyB64, bytes));
}

// ---- password-wrapped credentials -------------------------------------------
// Email+password sign-in without giving the server anything it can read: the
// browser wraps { token, priv } under a PBKDF2-derived AES-GCM key and the
// server stores only that blob. Unwrapping happens here at sign-in; a wrong
// password just fails the GCM tag. Wire: b64url( salt(16) || iv(12) || ct ),
// PBKDF2-SHA256 with PW_ITERATIONS.

export const PW_ITERATIONS = 310_000;

async function passwordKey(password, salt) {
  const raw = await crypto.subtle.importKey("raw", new TextEncoder().encode(password), "PBKDF2", false, ["deriveKey"]);
  return crypto.subtle.deriveKey(
    { name: "PBKDF2", hash: "SHA-256", salt, iterations: PW_ITERATIONS },
    raw, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]
  );
}

export async function wrapWithPassword(password, obj) {
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await passwordKey(password, salt);
  const pt = new TextEncoder().encode(JSON.stringify(obj));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, pt));
  const out = new Uint8Array(salt.length + iv.length + ct.length);
  out.set(salt, 0);
  out.set(iv, salt.length);
  out.set(ct, salt.length + iv.length);
  return bytesToB64url(out);
}

export async function openWithPassword(password, blobB64) {
  const buf = b64urlToBytes(blobB64);
  const key = await passwordKey(password, buf.slice(0, 16));
  const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: buf.slice(16, 28) }, key, buf.slice(28));
  return JSON.parse(new TextDecoder().decode(pt));
}

// ---- device-local sealing (the search index) -------------------------------
// The sealed search index (docs/sealed-search-index.md) is derived plaintext —
// a term list is readable content — so its shards persist in IndexedDB only
// as AES-GCM ciphertext under a NON-EXTRACTABLE device-local key that never
// leaves this browser. Wire shape matches Eleven's encryptBytes: iv(12)||ct.

export async function newLocalKey() {
  return crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
}

export async function localSealBytes(key, bytes) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, bytes));
  const out = new Uint8Array(iv.length + ct.length);
  out.set(iv, 0);
  out.set(ct, iv.length);
  return out;
}

export async function localOpenBytes(key, bytes) {
  const iv = bytes.slice(0, 12);
  const ct = bytes.slice(12);
  return new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv }, key, ct));
}
