// 🤖 Phrase sign-in, the crypto core — a generated word phrase that can both
// SIGN IN (prove it's you) and UNLOCK (open the vault), with nothing else.
// Ported from Keymail's phrase sign-in, with Eleven's own domain-separation
// strings everywhere, so a Keymail phrase can never collide with an Eleven
// one (same words → unrelated lookup id, keys and KEK).
//
// One deliberately slow stretch fans out (HKDF, distinct infos) into three
// independent values:
//   lookup id  names the account to the server (not secret, not reversible)
//   auth seed  an Ed25519 seed; the server holds only its public key
//   KEK        an AES-GCM key that wraps the vault DEK; it never leaves here
// The server never receives the phrase, the seed, the auth seed or the KEK.
// The KEK's wrap rides the vault's keys map as one more entry —
//     "phrase/v1": base64url( iv(12) || AES-GCM(KEK, rawDEK) )
// — exactly a passkey wrap's format (crypto.js wrapDEK), under a name no
// other entry can take ("/" never appears in a credential id; "device/" is
// the device wraps'). Readers skip entries they can't use; writers keep
// them (home/test/vault-keys.vectors.json).
//
// This module sends nothing and touches no DOM, so Node runs it exactly as
// the browser does (home/test/phrase.test.mjs). It is a CROSS-LANGUAGE WIRE
// CONTRACT — the Go server verifies what this signs and the native apps
// derive the same bytes: home/test/phrase.vectors.json pins them all.

import { bytesToB64url, b64urlToBytes, wrapDEK, unwrapDEK } from "./crypto.js";
import { hasWayInBeyondDevices } from "./devicekey.js";

// PHRASE_VERSION fixes every parameter below (salt, iterations, infos). It is
// global by design: a phrase-only person has no username to fetch a per-user
// salt by. Raising the cost later is a new version string (and a new
// keys-map entry name), never an edit here.
export const PHRASE_VERSION = "eleven-phrase-v1";

// 🤖 The Ed25519 library (~25 KB) is only needed to sign in with a phrase or
// save one, so it loads the first time either happens instead of with every
// home page. Both callers below are already async.
const loadEd = () => import("./vendor/noble-ed25519.mjs");
export const PHRASE_ENTRY = "phrase/v1";
export const PBKDF2_ITERATIONS = 600000;
const INFO_LOOKUP = "eleven-phrase-lookup";
const INFO_AUTH = "eleven-phrase-auth";
const INFO_KEK = "eleven-phrase-kek";
const AUTH_CONTEXT = "eleven-phrase-auth-v1";
const PURPOSES = ["register", "login"];

const te = new TextEncoder();

// normalisePhrase maps whatever was typed or pasted to the canonical phrase:
// NFKC, lowercase (toLowerCase is locale-independent), then every run of
// whitespace and/or "-" becomes one "-", with none left at either end. So
// "Maple Orbit  gravel-Tundra" and "maple-orbit-gravel-tundra" are one phrase.
export function normalisePhrase(text) {
  return String(text).normalize("NFKC").toLowerCase().replace(/[\s-]+/g, "-").replace(/^-|-$/g, "");
}

// derivePhrase stretches a CANONICAL phrase (normalisePhrase first) and
// derives the three values. PBKDF2-600k is deliberately slow — it is the
// whole cost an offline guesser pays per guess (docs/accounts-and-recovery.md
// § Phrase sign-in).
export async function derivePhrase(canonical) {
  const pw = await crypto.subtle.importKey("raw", te.encode(canonical), "PBKDF2", false, ["deriveBits"]);
  const seed = new Uint8Array(await crypto.subtle.deriveBits(
    { name: "PBKDF2", hash: "SHA-256", salt: te.encode(PHRASE_VERSION), iterations: PBKDF2_ITERATIONS }, pw, 256));
  const ikm = await crypto.subtle.importKey("raw", seed, "HKDF", false, ["deriveBits", "deriveKey"]);
  const params = (info) => ({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: te.encode(info) });
  const lookupId = bytesToB64url(new Uint8Array(await crypto.subtle.deriveBits(params(INFO_LOOKUP), ikm, 256)));
  const authSeed = new Uint8Array(await crypto.subtle.deriveBits(params(INFO_AUTH), ikm, 256));
  const kek = await crypto.subtle.deriveKey(
    params(INFO_KEK), ikm, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  seed.fill(0);
  return { lookupId, authSeed, kek };
}

// phrasePublicKey is the raw 32-byte Ed25519 public key, base64url.
export async function phrasePublicKey(authSeed) {
  const ed = await loadEd();
  return bytesToB64url(await ed.getPublicKeyAsync(authSeed));
}

// phraseAuthMessage is the exact byte string that gets signed:
//   "eleven-phrase-auth-v1" ‖ 0x00 ‖ purpose ‖ 0x00 ‖ challenge(32) ‖ rpId
// The purpose is bound in so a login signature can't be replayed as a
// register, and the RP ID (the home host) so it can't be replayed against
// another home server.
export function phraseAuthMessage(purpose, challengeBytes, rpId) {
  if (!PURPOSES.includes(purpose)) throw new Error("bad phrase purpose");
  if (!(challengeBytes instanceof Uint8Array) || challengeBytes.length !== 32) throw new Error("phrase challenge must be 32 bytes");
  const parts = [te.encode(AUTH_CONTEXT), Uint8Array.of(0), te.encode(purpose), Uint8Array.of(0), challengeBytes, te.encode(rpId)];
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

// signPhraseChallenge signs a server challenge (base64url of 32 raw bytes)
// and returns the 64-byte Ed25519 signature, base64url.
export async function signPhraseChallenge(authSeed, purpose, challengeB64u, rpId) {
  const msg = phraseAuthMessage(purpose, b64urlToBytes(challengeB64u), rpId);
  const ed = await loadEd();
  return bytesToB64url(await ed.signAsync(msg, authSeed));
}

// wrapDEKForPhrase / unwrapDEKWithPhrase: the keys-map entry's value. The
// same iv||ct shape as a passkey wrap, with a fresh random IV every wrap.
export function wrapDEKForPhrase(dek, kek) {
  return wrapDEK(dek, kek);
}
export function unwrapDEKWithPhrase(wrappedB64, kek) {
  return unwrapDEK(wrappedB64, kek);
}

// hasPhraseEntry: does this keys map carry a phrase wrap? (The sealed card
// offers "Use a secure phrase" only when it does — decision 4.)
export function hasPhraseEntry(keys) {
  return !!(keys && typeof keys[PHRASE_ENTRY] === "string" && keys[PHRASE_ENTRY]);
}

// The vault edits, pure (Node-tested). A phrase's wrap rides the keys map;
// its "saved on" date rides INSIDE the encrypted object (obj.phrase =
// { added }) — like a device's label, never in the clear header. Both keep
// every other entry and field exactly as they were: the forward-compat rule
// every reader and writer of the vault keeps (vault-keys.vectors.json).
export function withPhraseWrap(vault, wrap, added, tag = "") {
  const obj = { ...vault.obj, phrase: { added } };
  if (tag && !accountTagOf(obj)) obj.accountTag = tag; // set once, never changed
  return { obj, keys: { ...vault.keys, [PHRASE_ENTRY]: wrap } };
}

export function withoutPhrase(vault) {
  const keys = { ...vault.keys };
  delete keys[PHRASE_ENTRY];
  const obj = { ...vault.obj };
  delete obj.phrase;
  return { obj, keys };
}

// The password-manager username for this account's phrase (decision 8,
// amended): "Eleven account · K7QX". A fixed "Eleven account" would make a
// second account's phrase overwrite the first in managers that key entries
// by username; the tag is random, per account, and means nothing outside it
// — it rides INSIDE the encrypted vault (obj.accountTag) like a device's
// label, made once and kept by every writer.
const TAG_ALPHABET = "ABCDEFGHJKMNPQRSTVWXYZ23456789"; // no 0/O, 1/I/L, U
export function newAccountTag(rand = (n) => crypto.getRandomValues(new Uint8Array(n))) {
  let out = "";
  while (out.length < 4) {
    for (const b of rand(8)) {
      if (b < 240 && out.length < 4) out += TAG_ALPHABET[b % 30]; // 240 = 8·30: no modulo bias
    }
  }
  return out;
}
export function accountTagOf(obj) {
  const t = obj && obj.accountTag;
  return typeof t === "string" && /^[A-Z0-9]{4}$/.test(t) ? t : "";
}
export function phraseUsername(base, tag) {
  return tag ? base + " · " + tag : base;
}

// makePhraseAnswer: what home does with a space welcome's "#make-phrase"
// (home.js consumeMakePhraseLink) — "card" when there's no phrase (server's
// word or a wrap) and 🤖 nothing but device keys opens the list, however many
// devices that is (hasWayInBeyondDevices says why); otherwise "covered".
// Never a plain make over an existing phrase.
export function makePhraseAnswer({ serverHasPhrase, keys, livePasskeys = null }) {
  if (serverHasPhrase || hasPhraseEntry(keys)) return "covered";
  return hasWayInBeyondDevices(keys, livePasskeys) ? "covered" : "card";
}

// phraseAddedAt is the phrase's saved-on time (epoch ms), 0 when unknown.
export function phraseAddedAt(obj) {
  const p = obj && obj.phrase;
  return p && typeof p.added === "number" ? p.added : 0;
}
