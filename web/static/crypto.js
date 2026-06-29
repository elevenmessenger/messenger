// All message encryption happens in the browser. The AES-GCM key is carried in
// the secret link's #fragment and never sent to the server. The server only
// ever stores/relays the opaque blobs produced here.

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

export async function generateKey() {
  const key = await crypto.subtle.generateKey(
    { name: "AES-GCM", length: 256 },
    true,
    ["encrypt", "decrypt"]
  );
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", key));
  return { key, b64: bytesToB64url(raw) };
}

export async function importKey(b64) {
  return crypto.subtle.importKey(
    "raw",
    b64urlToBytes(b64),
    "AES-GCM",
    true,
    ["encrypt", "decrypt"]
  );
}

// encrypt returns base64url( iv(12) || ciphertext ).
export async function encrypt(key, obj) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const pt = new TextEncoder().encode(JSON.stringify(obj));
  const ct = new Uint8Array(
    await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, pt)
  );
  const combined = new Uint8Array(iv.length + ct.length);
  combined.set(iv, 0);
  combined.set(ct, iv.length);
  return bytesToB64url(combined);
}

export async function decrypt(key, blob) {
  const data = b64urlToBytes(blob);
  const iv = data.slice(0, 12);
  const ct = data.slice(12);
  const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv }, key, ct);
  return JSON.parse(new TextDecoder().decode(pt));
}

// Binary variants for file/image uploads. Returns/accepts raw iv(12)||ciphertext
// bytes (Uint8Array) so attachments upload as octet-stream, not base64.
export async function encryptBytes(key, bytes) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(
    await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, bytes)
  );
  const out = new Uint8Array(iv.length + ct.length);
  out.set(iv, 0);
  out.set(ct, iv.length);
  return out;
}

export async function decryptBytes(key, bytes) {
  const iv = bytes.slice(0, 12);
  const ct = bytes.slice(12);
  const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv }, key, ct);
  return new Uint8Array(pt);
}

// ---- invite key-wrapping (see docs/invite-redesign.md) ------------------
// The invite secret T (base64url) derives a server lookup id + an AES wrapping
// key via HKDF. The server only ever stores the id and the wrapped key — never
// T — so it can't recover the group key.

// A fresh 128-bit invite secret.
export function randomSecret() {
  return bytesToB64url(crypto.getRandomValues(new Uint8Array(16)));
}

async function hkdf(tB64, info) {
  return crypto.subtle.importKey("raw", b64urlToBytes(tB64), "HKDF", false, ["deriveBits", "deriveKey"]).then((ikm) => ({
    ikm,
    params: { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: new TextEncoder().encode(info) },
  }));
}

// deriveInvite returns { id, wrapKey } from the secret T, domain-separated.
export async function deriveInvite(tB64) {
  const idd = await hkdf(tB64, "lchat-invite-id");
  const idBits = await crypto.subtle.deriveBits(idd.params, idd.ikm, 256);
  const wkd = await hkdf(tB64, "lchat-invite-wrap");
  const wrapKey = await crypto.subtle.deriveKey(
    wkd.params, wkd.ikm, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]
  );
  return { id: bytesToB64url(new Uint8Array(idBits)), wrapKey };
}

// wrap/unwrap the group key (base64url) under a derived wrapping CryptoKey.
export async function wrapGroupKey(groupKeyB64, wrapKey) {
  return bytesToB64url(await encryptBytes(wrapKey, b64urlToBytes(groupKeyB64)));
}
export async function unwrapGroupKey(wrappedB64, wrapKey) {
  return bytesToB64url(await decryptBytes(wrapKey, b64urlToBytes(wrappedB64)));
}
