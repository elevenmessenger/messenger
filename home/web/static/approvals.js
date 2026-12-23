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

// 🤖 pickWaiting: which request the approver's inbox takes up: the newest
// still waiting, the one the person just made. Home lists newest first, and
// `created` is whole seconds, so a tie keeps home's order. Native twin:
// HomeClient.pickWaiting.
export function pickWaiting(list) {
  let best = null;
  for (const x of list || []) {
    if (x.state !== "waiting" || !x.id || !x.commit) continue;
    if (!best || (x.created || 0) > (best.created || 0)) best = x;
  }
  return best && { id: best.id, commit: best.commit };
}

// pickNewer: the waiting request that came after `id`, the one this device is
// part-way through: those home lists ahead of it. When `id` is gone from the
// list (replaced or withdrawn), any waiting one will do.
export function pickNewer(list, id) {
  const at = (list || []).findIndex((x) => x.id === id);
  return pickWaiting(at < 0 ? list : list.slice(0, at));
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

// 🤖 Allow hands over the key, so it only counts once the code has been on
// screen long enough to be seen: a press already on its way when the code
// lands (Allow appears where nothing was) must not approve.
export const ALLOW_WAIT_MS = 800;
export function allowCounts(shownAt, now) {
  return shownAt > 0 && now - shownAt >= ALLOW_WAIT_MS;
}

// ---- 🤖 copy rules (flow 7; the native twins are HomeApprovalCopy) ----------

// approveDeviceName: the device a request names, as a short noun phrase.
// The apps name themselves "Eleven on iPhone", so a request from one reads
// "this iPhone"; a browser keeps its own name ("Safari on Mac").
export function approveDeviceName(label, demonstrative = "this") {
  const app = "Eleven on ";
  if (label && label.startsWith(app) && label.length > app.length) return demonstrative + " " + label.slice(app.length);
  return label || demonstrative + " device";
}

// approveCodeCaption: the line over the code, naming the screen to look
// across at: "The iPhone should show", "The Mac should show".
export function approveCodeCaption(label) {
  const app = "Eleven on ";
  let noun = "";
  if (label && label.startsWith(app)) noun = label.slice(app.length);
  else if (label && label.lastIndexOf(" on ") >= 0) noun = label.slice(label.lastIndexOf(" on ") + 4);
  return noun ? "The " + noun + " should show" : "The other device should show";
}

const ONLY_NOW = "Only allow it if you’re setting it up right now.";

// approverView: the approval screen per phase: title, note, caption, the
// two buttons and a closing footnote ("" = hidden). Allow exists only while
// comparing, never for a refused reveal.
export function approverView(s) {
  const prompt = "Let " + approveDeviceName(s.label) + " open your spaces?";
  switch (s.phase) {
    case "idle": case "contributing": case "revealing":
      return { title: "A device wants to open your spaces", note: ONLY_NOW, caption: "Getting the code…", go: "", no: "Not me", foot: "" };
    case "comparing":
      return { title: prompt, note: ONLY_NOW, caption: approveCodeCaption(s.label), go: "Allow", no: "Not me", foot: "" };
    case "approving":
      return { title: prompt, note: "Allowing…", caption: "", go: "", no: "", foot: "" };
    case "done":
      return { title: "Done", note: approveDeviceName(s.label, "That") + " can open your spaces now.", caption: "",
        go: "", no: "Close", foot: "You can remove it any time in Ways to unlock." };
    case "refused":
      return { title: "Don’t allow this request", note: "It doesn’t match what this device saw, so it may not be from you.",
        caption: "", go: "", no: "Close", foot: "" };
    case "declined":
      return { title: "Blocked", note: "Nothing was shared. That device still can’t open your spaces.", caption: "",
        go: "", no: "Close", foot: "If you didn’t start this, someone else may be able to sign in as you." };
    case "expired":
      // 🤖 newer: the device asked again while its code was up here.
      return { title: "That request is no longer open.", note: s.newer ? "The device asked again." : "", caption: "",
        go: s.newer ? "Show the new code" : "", no: "Close", foot: "" };
    default:
      return { title: "Something went wrong. Nothing was shared.", note: "", caption: "", go: "", no: "Close", foot: "" };
  }
}

// requesterCopy: the new browser's heading and line per phase. `stopped`:
// the person said the codes didn't match. 🤖 `home`: this page's host. The
// waiting line names it, because only the list of spaces here (or the app)
// ever sees a request; a space's own chat page never does.
export function requesterCopy(s, { busy = false, stopped = false, home = "home.elevenmessenger.com" } = {}) {
  switch (s.phase) {
    case "waiting":
      return { title: "Open Eleven on your other device",
        line: "Open the Eleven app, or go to " + home + " in a browser that already opens your spaces. Keep your list of spaces on screen there, not a chat, and it’ll ask about this browser." };
    case "comparing":
      return s.confirmed ? { title: "Now tap Allow on your other device", line: "" }
        : { title: "Same code on both?", line: "Your other device is showing a code too. Check they match." };
    case "claiming": return { title: "Unlocking your spaces…", line: "" };
    case "declined": return { title: "", line: "Your other device said no. You can ask again." };
    case "expired": return { title: "", line: "That request ran out. Open your list of spaces on your other device, then ask again." };
    case "failed": return { title: "", line: busy ? "Too many tries just now. Wait a minute, then ask again."
      : "Something went wrong. You can ask again." };
    case "cancelled": return { title: "", line: stopped ? "Stopped. Nothing was shared." : "" };
    default: return { title: "", line: "" };
  }
}
