// 🤖 homelockedout.js: "Other ways in" (mockups 08 and 11), the one screen
// behind the locked card's link, so that card is never a dead end. It lists
// what the person can still use: their saved key or phrase, being re-invited,
// Start fresh, or a different account, plus a support code. Start fresh makes a phrase, saves a new empty list under it, and home
// holds the old one for 30 days (home/startfresh.go). lockedout.js and
// lockedscreen.js decide what is offered.
//
// Lazy: home.js's openLockedOut imports it on the first tap.
import { b64urlToBytes, generateDEK, openBlob, sealBlob, unpackBlob } from "/static/crypto.js";
import { apiJSON, checkRemoved, fetchBlob } from "/static/backup-core.js";
import { ensureDevice, unlockWithDevice, withDeviceWrap, wrapDEKForDevice } from "/static/devicekey.js";
import { derivePhrase, withPhraseWrap, wrapDEKForPhrase } from "/static/phrase.js";
import { phraseRegisterer } from "/static/phraseauth.js";
import { freshList, heldDue, HELD_SEEN_KEY, mergeHeld, waysBack } from "/static/lockedout.js";
import {
  device, dekKey, LOCKOUT_SCREENS, setAnchors, setDevice, setLivePasskeys, setPendingIntent, setVault, state, vault,
} from "/static/homestate.js";
import { phraseAccountTag, sealedInfo, triedKeys } from "/static/homephrase.js";
import { lockedLead, startSignOut, unlockBy, withdrawRequest } from "/static/homedevices.js";
import { otherWays } from "/static/lockedscreen.js";
import { verbs } from "/static/homeverbs.js";
import { lt } from "/static/lockoutcopy.js";

const $ = (id) => document.getElementById(id);
const PROOF_MIN_MS = 3 * 60 * 1000; // making a phrase takes a while

let wired = false;
let supportCode = "";
let lostPhrase = false; // they came to Start fresh by "I've lost my phrase"
let justFresh = false; // "You're set up again" shows once, in this page

function userError(id) {
  const e = new Error(lt(id));
  e.userMessage = e.message;
  return e;
}
function say(id, text, kind = "") {
  $(id).textContent = text || "";
  $(id).className = "status" + (kind ? " " + kind : "");
}
function show(id, focus) {
  for (const s of LOCKOUT_SCREENS) $(s).classList.toggle("hidden", s !== id);
  if (focus) $(focus).focus();
}

// open: "out" (the ways left), "fresh" (are you sure) or "phrase" (carry on
// after the confirm step).
export function open(step = "out") {
  if (!wired) wire();
  verbs.hideVault();
  verbs.setStatus("");
  if (step === "fresh") {
    $("fresh-lost").classList.toggle("hidden", !lostPhrase);
    say("fresh-status", "");
    show("start-fresh", "fresh-title");
    return;
  }
  if (step === "phrase") { makePhrase(); return; }
  openOut();
}

async function openOut() {
  say("out-status", "");
  $("out-code").classList.add("hidden");
  paintWays(sealedInfo.ways);
  show("no-device", "out-title");
  const [listing, got] = await Promise.all([
    apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } }).catch(() => null),
    fetchBlob(state.token).catch(() => null),
  ]);
  if (listing) {
    supportCode = listing.account || "";
    setAnchors(listing.anchors || []);
    setLivePasskeys((listing.anchors || []).filter((a) => a.kind === "passkey").map((a) => a.id));
  }
  $("out-support").classList.toggle("hidden", !supportCode);
  if (listing && got) paintWays(waysBack({
    keys: unpackBlob(got.bytes).keys, anchors: listing.anchors || [], webauthn: !!window.PublicKeyCredential, tried: triedKeys(),
  }));
}
function paintWays(w) {
  lostPhrase = !!(w && w.lost);
  const o = otherWays(w, lockedLead());
  $("out-note").textContent = o.note;
  $("out-note").classList.toggle("hidden", !o.note);
  $("out-opens").classList.toggle("hidden", !(o.phrase || o.passkey || o.device));
  $("out-passkey").classList.toggle("hidden", !o.passkey);
  $("out-passkey").querySelector(".way-s").textContent = lt(w && w.tried ? "out.key.tried" : "out.key.sub");
  $("out-phrase").classList.toggle("hidden", !o.phrase);
  $("out-device").classList.toggle("hidden", !o.device);
  $("out-fresh").classList.toggle("hidden", !o.fresh);
}

function backToLocked() {
  show("");
  verbs.showSealedVault({ forApproval: true }); // the locked card itself, even mid-join
  $("locked-link").focus();
}
function pick(way) { backToLocked(); unlockBy(way); }

// askForInvite: the system share sheet, or the clipboard where there is none.
async function askForInvite(statusId) {
  const text = lt("invite.text");
  if (navigator.share) {
    try { await navigator.share({ text }); return; } catch (e) { if (e && e.name === "AbortError") return; }
  }
  try {
    await navigator.clipboard.writeText(text);
    say(statusId, lt("invite.copied"), "ok");
  } catch {
    say(statusId, text); // nothing left but to show it
  }
}

async function copyCode() {
  try {
    await navigator.clipboard.writeText(supportCode);
    say("out-status", lt("out.copied"), "ok");
  } catch {
    $("out-code").textContent = supportCode; // selectable, to copy by hand
    $("out-code").classList.remove("hidden");
  }
}

// ---- Start fresh -----------------------------------------------------------------

async function makePhrase() {
  withdrawRequest(); // a waiting request would hand over the key to the OLD list
  if (!verbs.freshProofFor(PROOF_MIN_MS)) {
    setPendingIntent({ kind: "start-fresh" });
    await verbs.ensureAnchorsFresh();
    show("");
    verbs.openMethodsConfirmStep();
    return;
  }
  show("");
  verbs.openPhraseMake("make", "fresh");
}

// phraseOptions: what the phrase card does differently when it's opened here.
export function phraseOptions() { return { onSave: saveFresh, skipDone: true }; }
export function phraseSaved() {
  justFresh = true;
  verbs.showVault(); // mid-join, this heads back to the space with its new key
}

// saveFresh: a new key for a new, empty list, wrapped for the phrase and for
// this browser. Nothing in this tab changes until home has taken it.
async function saveFresh(canonical) {
  const proof = verbs.freshProof();
  if (!proof) throw userError("fresh.expired");
  const now = Date.now();
  const derived = await derivePhrase(canonical);
  const dek = await generateDEK();
  let next = withPhraseWrap({ obj: freshList(now), keys: {} }, await wrapDEKForPhrase(dek, derived.kek), now, phraseAccountTag());
  const mine = device || await ensureDevice();
  setDevice(mine);
  if (mine) {
    next = withDeviceWrap(next, { id: mine.id, label: mine.label, pub: mine.pub, added: now }, await wrapDEKForDevice(dek, mine.pub));
  }
  const sealed = await sealBlob(next.obj, dek, next.keys);
  const registerer = await phraseRegisterer(derived, {
    fetch: async (...a) => { const r = await fetch(...a); checkRemoved(r); return r; },
  });
  try {
    for (let attempt = 0; attempt < 3; attempt++) {
      const got = await fetchBlob(state.token);
      if (!got) throw userError("fresh.failed");
      try {
        const { version } = await registerer.register({ token: state.token, proof, blob: sealed, ifMatch: got.version, fresh: true });
        await verbs.adoptDEK(dek);
        setVault({ obj: next.obj, keys: next.keys, version });
        setAnchors(null); // there's a phrase row now
        try { localStorage.setItem(HELD_SEEN_KEY, String(now)); } catch { /* it looks once, finds no key */ }
        return;
      } catch (e) {
        if (e && e.code === "vault-changed") continue; // the old list was saved meanwhile: hold that one
        if (e && e.code === "confirm") throw userError("fresh.expired");
        if (e && e.code === "phrase-taken") throw userError("fresh.taken");
        throw e && e.removed ? e : userError("fresh.failed");
      }
    }
    throw userError("fresh.failed");
  } finally {
    registerer.done();
  }
}

// paintRejoin: the empty list after starting fresh says what to do next.
export function paintRejoin() {
  if (!wired) wire();
  $("fresh-done").classList.toggle("hidden", !justFresh);
  $("fresh-rejoin").classList.remove("hidden");
}

// bringBackHeld: this browser opens the new list, and may still have its key to
// the old one. If so, the old list's spaces join the new list.
export async function bringBackHeld() {
  const seen = () => { try { return localStorage.getItem(HELD_SEEN_KEY) || ""; } catch { return ""; } };
  const mark = vault && dekKey && device ? heldDue(vault.obj, seen(), Date.now()) : "";
  if (!mark) return;
  const { held } = await apiJSON("/api/blob/held", { headers: { Authorization: "Bearer " + state.token } });
  let added = 0;
  const before = vault.obj;
  for (const h of held || []) {
    const bytes = b64urlToBytes(h.blob);
    const dek = await unlockWithDevice(unpackBlob(bytes).keys, device);
    if (!dek) continue;
    const merged = mergeHeld(vault.obj, (await openBlob(bytes, dek)).obj);
    vault.obj = merged.obj;
    added += merged.added;
  }
  if (added) {
    try { await verbs.saveVault(); } catch (e) { if (vault) vault.obj = before; throw e; }
    verbs.showVaultIfVisible();
    verbs.vaultStatus(lt(added === 1 ? "fresh.back.one" : "fresh.back.many", { n: added.toLocaleString() }), "ok");
  }
  try { localStorage.setItem(HELD_SEEN_KEY, mark); } catch { /* looks again next time */ }
}

function wire() {
  wired = true;
  for (const el of document.querySelectorAll("[data-lc]")) el.textContent = lt(el.dataset.lc);
  $("out-back").addEventListener("click", backToLocked);
  $("out-passkey").addEventListener("click", () => pick("passkey"));
  $("out-phrase").addEventListener("click", () => pick("phrase"));
  $("out-device").addEventListener("click", () => pick("device"));
  $("out-invite").addEventListener("click", () => askForInvite("out-status"));
  $("out-fresh").addEventListener("click", () => open("fresh"));
  $("out-account").addEventListener("click", startSignOut);
  $("out-copy").addEventListener("click", copyCode);
  $("fresh-back").addEventListener("click", () => open("out"));
  $("fresh-no").addEventListener("click", () => open("out"));
  $("fresh-go").addEventListener("click", makePhrase);
  $("fresh-ask").addEventListener("click", () => askForInvite("vault-status"));
}
