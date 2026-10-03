// 🤖 Approve from a device you already use — rung 3 of the recovery ladder,
// the client half (the relay is home/approvals.go; the threat analysis is in
// docs/accounts-and-recovery.md § Approve from another device).
//
// A new browser (N) signs in with an identity anchor and lands sealed. A
// browser that's already unlocked (A) approves it by handing over the vault
// DEK wrapped to a key only N holds. The home server relays the exchange and
// must not be able to put ITS key in the middle. So both screens show a
// 6-digit code the person compares, and the code is commit-then-reveal so the
// relay can't grind it:
//
//   N: keys (pubN, privN), nonceN              → commit = H1(pubN ‖ nonceN)
//   A: sees the commit; keys (pubA, privA), nonceA → contributes pubA, nonceA
//   N: reveals pubN, nonceN (+ its name sealed to pubA)
//   A: checks H1(pubN ‖ nonceN) == the commit it saw BEFORE contributing
//   both: code = H2(pubN ‖ nonceN ‖ pubA ‖ nonceA) → 6 digits
//   A: (codes match, person taps Approve) wrap = pubA ‖ iv ‖ AES-GCM(ECDH(privA, pubN)…, DEK)
//   N: (codes match, person taps "The codes match") checks the wrap's first
//      65 bytes are pubA, unwraps with privN
//
//   H1 = SHA-256("eleven-approve-commit-v1" ‖ …), H2 = SHA-256("eleven-approve-sas-v1" ‖ …)
//   code = big-endian uint32 of H2[0..4] mod 1,000,000, zero-padded to 6 digits
//
// Why a relay can't win: to sit in the middle it must pick the key it shows A
// (a fake N commitment) before A's nonce exists, and the key it shows N (a
// fake pubA/nonceA) before N's nonce is revealed. Neither side's code is then
// something it can steer, so the two screens agree with probability 10⁻⁶ —
// one guess, visible when it fails, on a single-use request. That's why BOTH
// people-taps matter: A's "Approve" guards the DEK going out; N's "The codes
// match" guards N against adopting a DEK the relay chose (the wrap check ties
// what N adopts to the pubA its code covered).
//
// Pure helpers + the two state machines are Node-tested
// (home/test/approvals.test.mjs, against home/test/approve.vectors.json —
// the same file the native follow-up implements).

import {
  b64urlToBytes, bytesToB64url, wrapToPublicKey, wrapFromKey, unwrapWithPrivateKey, senderPubOf,
} from "./crypto.js";

export const COMMIT_LABEL = "eleven-approve-commit-v1";
export const SAS_LABEL = "eleven-approve-sas-v1";
const EC = { name: "ECDH", namedCurve: "P-256" };

async function sha256(label, ...partsB64) {
  const parts = [new TextEncoder().encode(label), ...partsB64.map(b64urlToBytes)];
  const buf = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) { buf.set(p, o); o += p.length; }
  return new Uint8Array(await crypto.subtle.digest("SHA-256", buf));
}

export async function commitFor(pubN, nonceN) {
  return bytesToB64url(await sha256(COMMIT_LABEL, pubN, nonceN));
}

// sasFromDigest: the 6 digits from a digest's first four bytes.
export function sasFromDigest(d) {
  const n = ((d[0] << 24) >>> 0) + (d[1] << 16) + (d[2] << 8) + d[3];
  return String(n % 1000000).padStart(6, "0");
}

export async function sasFor(pubN, nonceN, pubA, nonceA) {
  return sasFromDigest(await sha256(SAS_LABEL, pubN, nonceN, pubA, nonceA));
}

// formatSAS groups the code for reading aloud / comparing: "123 456".
export function formatSAS(code) {
  return code.slice(0, 3) + " " + code.slice(3);
}

// spokenSAS is the screen-reader name: digits read one by one.
export function spokenSAS(code) {
  return "Code " + code.split("").join(" ");
}

// cleanLabel keeps a device name displayable: no control characters, short,
// never empty. It arrives from the other browser (sealed, but still input).
export function cleanLabel(s) {
  const t = String(s || "").replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, "").trim();
  return (t.length > 60 ? t.slice(0, 60) : t) || "A browser";
}

export function randomNonce() {
  return bytesToB64url(crypto.getRandomValues(new Uint8Array(32)));
}

// newApprovalKeys: a one-exchange keypair, private half non-extractable.
export async function newApprovalKeys() {
  const kp = await crypto.subtle.generateKey(EC, false, ["deriveBits"]);
  return {
    priv: kp.privateKey,
    pub: bytesToB64url(new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey))),
    nonce: randomNonce(),
  };
}

export async function sealLabel(label, pubA) {
  return wrapToPublicKey(bytesToB64url(new TextEncoder().encode(cleanLabel(label))), pubA);
}

export async function openLabel(sealed, privA) {
  try {
    return cleanLabel(new TextDecoder().decode(await unwrapWithPrivateKey(sealed, privA)));
  } catch {
    return "A browser";
  }
}

// wrapForNewDevice (approver): the DEK to pubN, FROM the approver's key.
export async function wrapForNewDevice(dek, pubN, keysA) {
  const raw = new Uint8Array(await crypto.subtle.exportKey("raw", dek));
  return wrapFromKey(bytesToB64url(raw), pubN, keysA.priv, keysA.pub);
}

// openHandover (new device): refuses any wrap not made from the pubA the
// code covered, then unwraps the DEK.
export async function openHandover(wrap, privN, pubA) {
  if (senderPubOf(wrap) !== pubA) throw new Error("not from the approving device");
  const raw = await unwrapWithPrivateKey(wrap, privN);
  if (raw.length !== 32) throw new Error("not a vault key");
  return crypto.subtle.importKey("raw", raw, "AES-GCM", true, ["encrypt", "decrypt"]);
}

// ---- the new device's state machine ---------------------------------------------
//
// phases: idle → waiting (request open) → comparing (code on screen)
//   → claiming, only once BOTH the person said the codes match AND the
//     approver approved (either order) → done.
// Terminal: done | declined | expired | cancelled | failed.

const TERMINAL = new Set(["done", "declined", "expired", "cancelled", "failed"]);

export function newDeviceStep(s, ev) {
  if (TERMINAL.has(s.phase) && ev.type !== "restart") return s;
  switch (ev.type) {
    case "restart":
      return { phase: "idle" };
    case "opened":
      return s.phase === "idle" ? { ...s, phase: "waiting", id: ev.id } : s;
    case "contributed":
      return s.phase === "waiting"
        ? { ...s, phase: "comparing", pubA: ev.pubA, nonceA: ev.nonceA, code: ev.code, confirmed: false, approved: false }
        : s;
    case "confirmed":
      if (s.phase !== "comparing") return s;
      return s.approved ? { ...s, confirmed: true, phase: "claiming" } : { ...s, confirmed: true };
    case "approved":
      if (s.phase !== "comparing") return s;
      return s.confirmed ? { ...s, approved: true, phase: "claiming" } : { ...s, approved: true };
    case "claimed":
      return s.phase === "claiming" ? { ...s, phase: "done" } : s;
    case "declined":
    case "expired":
    case "cancelled":
    case "failed":
      return { ...s, phase: ev.type };
    default:
      return s;
  }
}

// ---- the approver's state machine -------------------------------------------------
//
// phases: idle → contributing (the commit is pinned HERE, before our nonce
//   goes out) → revealing (waiting for N to open it) → comparing (commit
//   verified, code on screen) → approving → done.
// A reveal that doesn't match the pinned commit goes to "refused" — never to
// comparing, so there's never an Approve button for it.

const A_TERMINAL = new Set(["done", "declined", "refused", "expired", "failed"]);

export function approverStep(s, ev) {
  if (A_TERMINAL.has(s.phase) && ev.type !== "restart" && !(s.phase === "refused" && ev.type === "declined")) return s;
  switch (ev.type) {
    case "restart":
      return { phase: "idle" };
    case "review":
      return s.phase === "idle" ? { phase: "contributing", id: ev.id, commit: ev.commit } : s;
    case "contributed":
      return s.phase === "contributing" ? { ...s, phase: "revealing" } : s;
    case "revealed":
      if (s.phase !== "revealing") return s;
      return ev.commitOK
        ? { ...s, phase: "comparing", code: ev.code, label: ev.label, pubN: ev.pubN }
        : { ...s, phase: "refused" };
    case "approve":
      return s.phase === "comparing" ? { ...s, phase: "approving" } : s;
    case "approved":
      return s.phase === "approving" ? { ...s, phase: "done" } : s;
    case "declined":
    case "expired":
    case "failed":
      return { ...s, phase: ev.type };
    default:
      return s;
  }
}
