// The enrolment page. An instance (e.g. family.example.com) navigates here (same
// tab) to add itself to the user's passkey-protected backup. Passkeys are bound
// to THIS origin, so the instance can't run the ceremony — it hands us the
// server entry (its URL + the user's session) in our URL FRAGMENT, which never
// reaches any server (same model as invite secrets). We show exactly what's
// being added, run the passkey ceremony here (a plain top-level page — Safari
// blocks WebAuthn in a cross-origin-opened popup, which is why this is a
// navigation, not window.open), merge it into the encrypted blob, and redirect
// back to the instance with a one-time nonce it can verify.
//
// No inbound postMessage listener and no secret ever leaves here — the handoff
// in is one-way via the fragment, the handoff back is a redirect carrying only
// the nonce. The single trust control on the entry is the confirmation card
// below — the user sees what's being added before anything is written.
//
// 🤖 The device-held key (devicekey.js) makes the ceremony optional: a
// browser signed in at home — any door, this tab or the 30-day
// stay-signed-in token — saves with no prompt at all, because this
// browser's own key opens (or, for a brand-new account, starts) the vault.
// Every save also leaves this browser's wrap in the blob. The passkey
// ceremony below remains for browsers with no session or no key.

import {
  b64urlToBytes, kekFromPRF, generateDEK, importDEK, exportDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import { beginRegister, beginLogin, runRegister, runLogin, fetchBlob, putBlob, onSessionRemoved } from "/static/backup-core.js";
import { reuseCandidate, liveToken, pendingKeysFor, PENDING_KEYS_KEY, forgetRemovedSession } from "/static/sessionreuse.js";
import {
  ensureDevice, trustDEK, unlockWithDevice, wrapDEKForDevice, withDeviceWrap, deviceEntryOf,
  deviceWrapCount, MAX_DEVICE_WRAPS, forgetDevice, isTombstoned, withoutTombstone,
} from "/static/devicekey.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import { clearTombstone, spaceLabel, spaceName } from "/static/serverlist.js";
import { joinWhereLine } from "/static/joinreturn.js";
import { keepSavedSeed, seedConflict } from "/static/pqcarry.js";
import { afterReuse, bootShowsCard, NO_WEBAUTHN_LINE } from "/static/enrollgate.js";
import { OWED_KEY, owesWayIn, TRIP_KEY, tripRecord } from "/static/wayin.js";

const $ = (id) => document.getElementById(id);
// 🤖 Whether this browser can run a ceremony at all — gates only the ceremony
// paths; the live-session save works without it (enrollgate.js).
const hasWebAuthn = !!window.PublicKeyCredential;
function setStatus(msg, kind) {
  const el = $("status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// ---- read the entry from our fragment ----------------------------------------

function readPayload() {
  const raw = location.hash.slice(1);
  if (!raw) return null;
  try {
    const json = new TextDecoder().decode(b64urlToBytes(raw));
    const p = JSON.parse(json);
    if (!p || !p.entry || typeof p.entry.url !== "string") return null;
    // The entry URL must parse — it's where we send the user back to.
    new URL(p.entry.url);
    return p;
  } catch {
    return null;
  }
}

const payload = readPayload();
// Drop the secret-bearing fragment from the address bar as soon as we've read it.
try { history.replaceState(null, "", location.pathname); } catch {}

// The instance may pass a small branding photo for the confirmation card. It's
// display-only chrome and untrusted (anyone can craft a fragment), so we accept
// it only if it's an inline image data: URI, render it via .src (never innerHTML),
// and keep it OUT of the persisted entry — the backup blob is size-capped, and the
// photo is public branding, not part of the credentials.
let entryIcon = null;
if (payload && payload.entry) {
  if (typeof payload.entry.icon === "string" &&
      /^data:image\/(png|jpeg|webp);base64,/.test(payload.entry.icon)) {
    entryIcon = payload.entry.icon;
  }
  delete payload.entry.icon;
}

// Where to send the user back to. The instance passes its origin as `ret`; fall
// back to the entry URL's origin. Only ever a bare origin, and we append only a
// non-secret nonce marker — never blob contents, tokens, or keys leave here.
const returnOrigin = payload ? new URL(payload.ret || payload.entry.url).origin : null;

// goBack returns to the chat. On success we carry the one-time nonce the
// instance gave us, so it can trust the redirect is genuine; on cancel, nothing.
// In the native case there's no useful redirect target (this opened in the
// system browser, which has no session for the instance), so we just end here.
function goBack(withNonce) {
  if (payload && payload.native) {
    setStatus(withNonce
      ? "All saved. You can close this tab and return to Eleven."
      : "You can close this tab and return to Eleven.", withNonce ? "ok" : "");
    return;
  }
  if (!returnOrigin) return;
  const frag = withNonce && payload.nonce ? "#lchat_backup=" + encodeURIComponent(payload.nonce) : "";
  location.replace(returnOrigin + "/" + frag);
}

// ---- merge one entry into the (possibly new) blob ----------------------------

// Upsert the entry into a servers list by url (last-writer-wins per url),
// replacing IN PLACE — enrolment must never shuffle a curated list, and the
// starred flag survives the upgrade.
function upsert(servers, entry) {
  const list = (servers || []).slice();
  const i = list.findIndex((s) => s.url === entry.url);
  if (i < 0) return [...list, entry];
  list[i] = list[i].starred ? { ...entry, starred: true } : entry;
  return list;
}

// The credentials that actually grant access to an instance — what a replace
// would swap out. Compared to decide whether an incoming entry is a benign
// re-save (identical) or a genuine change worth an explicit confirmation.
function credFingerprint(entry) {
  const c = entry.credentials || {};
  return JSON.stringify([c.token || "", c.userPub || "", c.userPriv || ""]);
}

// Ceremony options are pre-fetched on load (see boot) so a button click reaches
// navigator.credentials.* WITHOUT an intervening network await — Safari drops
// transient activation across a fetch and then rejects the ceremony. Held as
// resolved values; refreshed after any failure so a retry has a fresh challenge.
let regBegin = null, loginBegin = null;
function prefetch() {
  beginRegister().then((v) => { regBegin = v; }).catch(() => { regBegin = null; });
  beginLogin().then((v) => { loginBegin = v; }).catch(() => { loginBegin = null; });
}

// saveSecurely is the primary path: sign in to the account you already have and
// add this chat to it. Sign-in stays first so a returning user always adds to
// their one account instead of accidentally starting a second — but someone who
// KNOWS they're new never has to fail a ceremony to find their path: the
// up-front "I'm new" button (createAndAdd) runs the register path directly.
async function saveSecurely() {
  disable();
  // The live-session fast path (#1378): the create→setup→enrol journey is
  // same-tab by design, so the tab that just created this space usually still
  // holds a live session — the link token plus the tab-scoped DEK
  // (home.js § session state). Both were minted by a full ceremony in this
  // very tab, and both are validated against the server below, so reusing
  // them grants nothing a fresh assertion wouldn't — it just spares the user
  // a Face ID for an account this tab is already signed into, and closes the
  // second-account trapdoor a dismissed assertion opened (offerCreate).
  if (await trySessionReuse()) return;
  if (!hasWebAuthn) { afterReuseFailed(); return; } // no ceremony to fall back to here
  setStatus("Looking for your sign-in…", "busy");
  let login;
  try {
    login = await runLogin(loginBegin);
  } catch (e) {
    // NotAllowedError here means no sign-in on an authenticator (or the prompt
    // was dismissed). Offer to create one — with a way back to sign-in so a
    // returning user who dismissed doesn't accidentally start a second account.
    if (e && e.name === "NotAllowedError") {
      if (sealedHere) { offerUnlockAtHome(); return; }
      offerCreate();
      return;
    }
    throw e;
  }
  await addWithLogin(login);
}

// 🤖 afterReuseFailed: the live session couldn't finish the save — pick the
// honest next step (enrollgate.js afterReuse): the ceremony buttons, the
// unlock-at-home pointer, or a plain "this browser can't" with only a way
// back (the space then says the save is still owed, with a Retry).
function afterReuseFailed() {
  const next = afterReuse({ webauthn: hasWebAuthn, sealed: sealedHere });
  if (next === "unlock-at-home") { offerUnlockAtHome(); return; }
  if (next === "no-webauthn") {
    $("save").classList.add("hidden");
    $("create-new").classList.add("hidden");
    setStatus(NO_WEBAUTHN_LINE, "error");
    enable();
    return;
  }
  enable();
}

// 🤖 offerUnlockAtHome: the person IS signed in here and HAS a saved list —
// this browser just can't open it yet. Creating a sign-in would fork a
// second account, so point home instead, where any way to unlock (or a
// device they already use) opens it once for good.
function offerUnlockAtHome() {
  showBody(); // a prompt: never behind the auto save's one-moment face
  const actions = $("actions");
  actions.textContent = "";
  setStatus("You’re signed in, but this browser can’t open your saved spaces yet. Unlock them on your Eleven home page, then come back and try again.");
  const home = document.createElement("a");
  home.className = "btn-link";
  home.href = "/";
  home.target = "_blank";
  home.rel = "noopener";
  home.textContent = "Open Eleven home";
  const retry = document.createElement("button");
  retry.className = "secondary";
  retry.textContent = "Try again";
  retry.addEventListener("click", () => saveSecurely().catch((e) => onError(e, "signin")));
  const back = document.createElement("button");
  back.className = "secondary";
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));
  actions.append(home, retry, back);
}

// This browser's device-key record (devicekey.js), loaded on first need.
// null = IndexedDB unavailable — the ceremony paths behave as before.
let device = null;
// sealedHere: the last fast-path attempt found a live sign-in and a saved
// list that this browser can't open yet — so a failed ceremony must NOT
// offer to create a second account (see saveSecurely).
let sealedHere = false;
// 🤖 removedHere: this page found this browser's removal tombstone on an
// automatic (session-reuse) save and forgot its key. From then on nothing
// here adds a wrap for this browser — not even a freshly minted key on a
// retried save — until a ceremony (an explicit unlock) runs.
let removedHere = false;

// 🤖 Removed from "Your devices" (home/devicesessions.go): home answered with
// "removed" — forget this browser's key and session; the save falls back to
// the ceremony, and the home page explains when it next opens.
onSessionRemoved(() => {
  forgetRemovedSession(sessionStorage, localStorage);
  device = null;
  forgetDevice().catch(() => {});
});

function removedError() {
  const e = new Error("This browser was removed from your Eleven account.");
  e.removed = true;
  return e;
}

// withThisDevice adds this browser's wrap to an { obj, keys } about to be
// sealed — idempotent, capped (refuse, never evict) — and trusts the DEK,
// which every caller here holds legitimately (a ceremony's PRF, this tab's
// own session, this browser's own verified wrap, or one it just minted).
// 🤖 A browser removed in "Your devices" never quietly adds itself back:
// only an explicit unlock (the ceremony) clears its tombstone; a reused
// session that finds it forgets this browser's key instead.
async function withThisDevice(vault, dek, { explicit = false } = {}) {
  if (removedHere && !explicit) throw removedError(); // before ensureDevice could mint a new key
  device = device || await ensureDevice();
  if (!device) return vault;
  const removed = isTombstoned(vault.obj, device.id);
  if (removed && !explicit) {
    removedHere = true;
    forgetRemovedSession(sessionStorage, localStorage);
    await forgetDevice();
    device = null;
    throw removedError();
  }
  if (explicit) removedHere = false;
  if (removed) vault = { obj: withoutTombstone(vault.obj, device.id), keys: vault.keys };
  await trustDEK(device, dek);
  const have = deviceEntryOf(vault.keys, device);
  const named = !!(vault.obj.devices && vault.obj.devices[device.id]);
  if (have && named && !removed) return vault;
  if (!have && deviceWrapCount(vault.keys) >= MAX_DEVICE_WRAPS) return vault;
  // A wrap home already minted for this browser (the pending stash) just
  // gains its label here; otherwise mint one.
  const wrap = have || await wrapDEKForDevice(dek, device.pub);
  return withDeviceWrap(vault, { id: device.id, label: device.label, pub: device.pub, added: Date.now() }, wrap);
}

// rememberSession leaves this tab signed in at home (same origin, same tab
// as the home page in the create → setup → enrol journey), so home's list
// opens with the very DEK this save used.
async function rememberSession(token, dek) {
  try {
    sessionStorage.setItem("home_token", token);
    sessionStorage.setItem("home_dek", await exportDEK(dek));
    sessionStorage.removeItem(PENDING_KEYS_KEY);
  } catch { /* no storage — home re-opens with this browser's key instead */ }
}

// trySessionReuse: false = no usable live session, run the ceremony. True =
// the save was handled end-to-end (or genuinely failed — those errors
// propagate to onError like the ceremony path's). Every soft failure —
// no token, a dead token, a DEK that can't open the blob — falls back to
// the ceremony rather than guessing.
async function trySessionReuse() {
  sealedHere = false;
  let token = "", tabDEK = "";
  try {
    const cand = reuseCandidate(sessionStorage);
    if (cand) ({ token, dek: tabDEK } = cand);
    else token = liveToken(sessionStorage, localStorage);
  } catch { return false; }
  if (!token) return false;
  let got;
  try {
    setStatus("Checking your sign-in…", "busy");
    got = await fetchBlob(token); // throws on a dead token (401)
  } catch {
    setStatus("", "");
    return false;
  }
  if (!got) return startVaultHere(token, tabDEK);
  let dek = null, opened = null;
  // This tab's own DEK first (home just opened the list), then this
  // browser's own wrap.
  if (tabDEK) {
    try { dek = await importDEK(tabDEK); opened = await openBlob(got.bytes, dek); } catch { dek = null; }
  }
  if (!dek) {
    device = device || await ensureDevice();
    dek = await unlockWithDevice(unpackBlob(got.bytes).keys, device);
    if (dek) {
      try { opened = await openBlob(got.bytes, dek); } catch { dek = null; }
    }
  }
  if (!dek) {
    // Signed in, the list exists, and this browser can't open it yet.
    // Clear the busy status before falling back: in auto mode nothing else
    // repaints, so "Checking your sign-in…" would sit under the re-enabled
    // buttons like a stuck spinner.
    sealedHere = true;
    setStatus("", "");
    return false;
  }
  await rememberSession(token, dek);
  try {
    await applyEntry({ token, dek, got, opened });
  } catch (e) {
    // 🤖 This browser was removed in "Your devices": its session no longer
    // speaks for it — fall back to the ceremony (an explicit unlock).
    if (e && e.removed) { setStatus("", ""); return false; }
    throw e;
  }
  return true;
}

// startVaultHere is a signed-in account's FIRST save with no ceremony: a
// fresh account (any door) has no blob yet, so this browser starts one —
// the tab's DEK when home already minted it (carrying the wraps home
// stashed, e.g. a passkey added before any space), else a new DEK — sealed
// to this browser's key. Blob-existence stays the server's
// creation-eligibility gate: this is exactly "the first space enrols".
// Never writes a blob nothing could open: no device key and no stashed wrap
// → false, and the ceremony path takes over.
async function startVaultHere(token, tabDEK) {
  let dek = null, keys = {};
  if (tabDEK) {
    try { dek = await importDEK(tabDEK); keys = pendingKeysFor(sessionStorage, tabDEK) || {}; } catch { dek = null; keys = {}; }
  }
  if (!dek) dek = await generateDEK();
  const vault = await withThisDevice({ obj: { v: 1, servers: [payload.entry] }, keys }, dek);
  if (!Object.keys(vault.keys).length) { setStatus("", ""); return false; }
  const sealed = await sealBlob(vault.obj, dek, vault.keys);
  const v = await putBlob(token, sealed, "0");
  if (v === null) {
    // Another device created the list a moment ago — go round again, now
    // down the existing-list path.
    return trySessionReuse();
  }
  await rememberSession(token, dek);
  succeed(vault.keys);
  return true;
}

// createBlobFor writes a fresh backup whose only server is this entry, keyed to
// the given credential (and this browser). Shared by "create a new passkey"
// and the "signed in but no backup yet" case, so both start a backup rather
// than fragmenting.
async function createBlobFor({ token, credId, prf }) {
  const kek = await kekFromPRF(prf);
  const dek = await generateDEK();
  const vault = await withThisDevice({
    obj: { v: 1, servers: [payload.entry] },
    keys: { [credId]: await wrapDEK(dek, kek) },
  }, dek);
  const sealed = await sealBlob(vault.obj, dek, vault.keys);
  const v = await putBlob(token, sealed, "0");
  if (v === null) throw new Error("That's already set up — sign in instead.");
  succeed(vault.keys);
}

// createAndAdd: register a brand-new sign-in, then save this chat under it.
async function createAndAdd() {
  disable();
  setStatus("Creating your sign-in…", "busy");
  let reg;
  try {
    reg = await runRegister(regBegin);
  } catch (e) {
    if (e.message === "no-prf") {
      setStatus("This passkey can't unlock your saved spaces in this browser. Try your device's own passkeys, or sign in another way.", "error");
      enable();
      return;
    }
    throw e;
  }
  await createBlobFor(reg);
}

// addWithLogin adds this chat to the backup behind an already-signed-in passkey.
async function addWithLogin({ token, credId, prf }) {
  if (!prf) {
    setStatus("You're signed in, but that passkey can't unlock your saved spaces in this browser. Try another way to unlock, or approve this browser from a device you already use.", "error");
    enable();
    return;
  }
  const got = await fetchBlob(token);
  if (!got) {
    // A passkey that has no backup yet — start one under it (don't send the user
    // off to make a second passkey).
    await createBlobFor({ token, credId, prf });
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("That sign-in can't unlock these spaces.", "error");
    enable();
    return;
  }
  const dek = await unwrapDEK(wrapped, kek);
  await applyEntry({ token, dek, got, opened: await openBlob(got.bytes, dek), explicit: true });
}

// applyEntry merges the payload entry into an unlocked blob and saves it —
// the shared tail of the ceremony path (addWithLogin) and the live-session
// fast path (trySessionReuse). Ends in succeed(), a terminal keep-what-I-have
// message, or a thrown error for onError.
async function applyEntry({ token, dek, got, opened, explicit = false }) {
  // If an entry with DIFFERENT credentials already exists for this host, adding
  // would overwrite the credentials the user already trusts. Anyone can open
  // this page with an arbitrary fragment, so a page that knows the host could
  // try to clobber a real saved entry with junk — a silent add wouldn't reveal
  // that. Require an explicit, host-specific replace confirmation.
  // Two cases merge silently instead: an identical re-save (harmless no-op),
  // and an existing entry with NO credentials — the address-only stub the
  // create-a-space flow saves. There's nothing to clobber; enrolment upgrades
  // the stub with this space's key (and its real name).
  let cur = got;
  const existing = (opened.obj.servers || []).find((s) => s.url === payload.entry.url);
  if (existing && existing.credentials && (credFingerprint(existing) !== credFingerprint(payload.entry) || seedConflict(existing, payload.entry))) {
    const ok = await confirmReplace(existing);
    if (!ok) {
      // The replace prompt replaced the action buttons, so this is terminal:
      // leave a clear message; the user goes back / closes the window.
      $("actions").classList.add("hidden");
      setStatus("Kept your existing access to this chat — nothing changed.", "ok");
      return;
    }
  }

  // Add the entry and save, retrying once on a version race. An explicit save
  // beats a removal tombstone (serverlist.js): re-enrolling a space the user
  // deleted on the home page must actually bring it back.
  for (let attempt = 0; attempt < 2; attempt++) {
    // An older device re-saving the same identity must not wipe the ML-KEM
    // seed a newer one saved (pqcarry.js).
    const saved = (opened.obj.servers || []).find((s) => s.url === payload.entry.url);
    let obj = { ...opened.obj, servers: upsert(opened.obj.servers, keepSavedSeed(saved, payload.entry)) };
    obj.removed = clearTombstone(obj.removed, payload.entry.url);
    if (!obj.removed) delete obj.removed;
    // 🤖 Every save leaves this browser able to open the list on its own.
    const withDev = await withThisDevice({ obj, keys: opened.keys }, dek, { explicit });
    obj = withDev.obj;
    const sealed = await sealBlob(obj, dek, withDev.keys);
    const v = await putBlob(token, sealed, cur.version);
    if (v !== null) return succeed(withDev.keys);
    cur = await fetchBlob(token);
    if (!cur) throw new Error("backup disappeared");
    opened = await openBlob(cur.bytes, dek);
  }
  throw new Error("couldn't save after a version conflict — try again");
}

// ---- UI plumbing --------------------------------------------------------------

// 🤖 showBody swaps the one-moment face (enroll.html #enroll-wait) for the
// card. Every visit but a silent save does this at boot.
function showBody() {
  $("enroll-wait").classList.add("hidden");
  $("enroll-body").classList.remove("hidden");
  $("status").classList.remove("hidden");
}

// Disable/enable every button currently in #actions — the set changes as the
// flow morphs (save → create/retry, or the replace prompt), so target them all.
function setBusy(busy) {
  $("actions").querySelectorAll("button").forEach((b) => { b.disabled = busy; });
}
function disable() { setBusy(true); }
function enable() { setBusy(false); }

// offerCreate: the fallback after a sign-in that found nothing (the up-front
// "I'm new" button skips straight to createAndAdd). Creating leads here — the
// sign-in just came back empty — with a way back to sign-in so a returning
// user who dismissed the prompt can't fragment into a second account.
function offerCreate() {
  showBody(); // a prompt: never behind the auto save's one-moment face
  const actions = $("actions");
  actions.textContent = "";
  setStatus("No sign-in was found on this device — or the prompt was cancelled.");

  const create = document.createElement("button");
  create.id = "create-fallback";
  create.textContent = "Create my sign-in";
  create.addEventListener("click", () => createAndAdd().catch((e) => onError(e, "create")));

  const retry = document.createElement("button");
  retry.className = "secondary";
  retry.textContent = "I already have a sign-in — try again";
  retry.addEventListener("click", () => saveSecurely().catch((e) => onError(e, "signin")));

  const back = document.createElement("button");
  back.className = "secondary";
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));

  actions.append(create, retry, back);
}

// confirmReplace shows a distinct, space-specific prompt before overwriting an
// existing entry (never the generic "add" copy), and resolves the user's choice.
// 🤖 It names the space by the EXISTING entry's name — that one comes from the
// person's own saved list, so it's trustworthy — and never repeats the
// fragment's (attacker-influenced) name or the space's address. All text is
// set via textContent, never interpolated as HTML.
function confirmReplace(existing) {
  // 🤖 This asks the person something, so the card must be up: the join's
  // hands-free save keeps the one-moment face over it, and a replace guard
  // waiting behind that face would hang the save invisibly.
  showBody();
  return new Promise((resolve) => {
    const actions = $("actions");
    actions.textContent = "";
    setStatus("");

    const q = document.createElement("p");
    q.textContent = `You already have “${spaceLabel(existing)}” saved. Replace your saved access to it? ` +
      "What you have now will be overwritten.";

    const replace = document.createElement("button");
    replace.textContent = "Replace my saved access";

    const cancel = document.createElement("button");
    cancel.className = "secondary";
    cancel.textContent = "Keep what I have";

    // Disable both so a double-click can't resolve twice; these replaced the
    // action buttons, so setBusy/enable won't touch them anyway.
    const settle = (v) => { replace.disabled = true; cancel.disabled = true; resolve(v); };
    replace.addEventListener("click", () => settle(true));
    cancel.addEventListener("click", () => settle(false));

    actions.append(q, replace, cancel);
  });
}

// 🤖 parkWayIn: only device keys open the list this save just wrote, so the
// person owes themselves a second one (wayin.js). Home asks for it, in this
// tab, then sends them on to the space. False = go straight back: another key
// already opens the list, the apps ask in their own screens, or this browser
// keeps no storage for home to pick the trip up from.
function parkWayIn(keys) {
  if (!payload || payload.native || !returnOrigin || !owesWayIn(keys)) return false;
  const back = returnOrigin + "/" + (payload.nonce ? "#lchat_backup=" + encodeURIComponent(payload.nonce) : "");
  try {
    if (!sessionStorage.getItem("home_dek")) return false;
    sessionStorage.setItem(TRIP_KEY, tripRecord(back, spaceName(payload.entry), Date.now()));
    localStorage.setItem(OWED_KEY, "1");
    return true;
  } catch { return false; }
}

function succeed(keys) {
  $("actions").classList.add("hidden");
  // Seal the tile's key badge (→ green check) and hold a short beat before
  // leaving, so success is legible instead of a flash before the redirect.
  $("badge").classList.add("sealed");
  // Report completion to the oracle (enrolstatus.go): the page that launched
  // this enrolment may never receive the redirect (iOS home-screen apps open
  // cross-origin links in an in-app overlay; the native wrapper hands off to
  // the system browser) — it polls /api/enroll-status with this same nonce
  // instead. Fire-and-forget, keepalive so it survives the redirect below.
  if (payload.nonce) {
    try {
      fetch("/api/enroll-done", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ nonce: String(payload.nonce) }),
        keepalive: true,
      }).catch(() => {});
    } catch {}
  }
  if (parkWayIn(keys)) {
    setStatus("Saved. One more step…", "ok");
    $("enroll-wait-msg").textContent = "Saved. One more step…";
    setTimeout(() => location.replace("/"), 700);
    return;
  }
  setStatus("Saved. Taking you back to your chat…", "ok");
  // A silent save never showed the card — say it on the face that's up.
  $("enroll-wait-msg").textContent = "Saved — taking you back…";
  setTimeout(() => goBack(true), 700); // returns with the one-time nonce so the instance trusts it
}

// onError renders a friendly, specific sentence for whichever ceremony the
// user was in (ceremony-errors.js), keeping the name+phase crumb parenthesised
// — that detail is deliberate; a bland "dismissed" hid the real signal.
const onError = (err, ceremony) => {
  try { console.error("[enrol] error", err && err.phase, err); } catch {}
  setStatus(formatCeremonyError(err, ceremony), "error");
  enable();
  prefetch(); // a used/failed ceremony's options are spent — refresh for a retry
};

// ---- boot ---------------------------------------------------------------------

if (!payload) {
  setStatus("This page was opened without a valid request. Go back to your chat and try again.", "error");
  $("actions").classList.add("hidden");
  $("entry").classList.add("hidden"); // no entry to show — a placeholder tile would mislead
} else {
  // The payload is valid, so the tile can name the chat even when the ceremony
  // can't run (a placeholder "This chat" under an error would mislead).
  // 🤖 By name, never the address; the quiet line under it appears only for a
  // space outside Eleven's own hosting (joinWhereLine — the name rides an
  // attacker-craftable fragment, and there the address is worth a glance).
  $("entry-name").textContent = spaceName(payload.entry) || "This space";
  $("entry-host").textContent = joinWhereLine(payload.entry.url);
  if (entryIcon) {
    const img = $("entry-icon");
    img.src = entryIcon; // validated data:image URI; set via .src, never innerHTML
    img.classList.remove("hidden");
    $("entry-glyph").classList.add("hidden"); // the photo takes the glyph's spot
  }
}
// 🤖 No WebAuthn (an in-app browser, typically) no longer stops the page
// here: the live-session save needs none, so it still runs — on Save, or
// hands-free for the join (enrollgate.js says why). Only the ceremony
// buttons stand down, and only once the session can't do it does the page
// say this browser can't (afterReuseFailed).
if (payload) {
  // Pre-fetch ceremony options now, while the user reads the card — so either
  // button's click reaches the authenticator inside the gesture (Safari
  // activation, see prefetch): regBegin covers "I'm new", loginBegin the sign-in.
  if (hasWebAuthn) prefetch();
  else $("create-new").classList.add("hidden"); // registering needs WebAuthn; nothing to offer
  $("save").addEventListener("click", () => saveSecurely().catch((e) => onError(e, "signin")));
  $("create-new").addEventListener("click", () => createAndAdd().catch((e) => onError(e, "create")));

  // A way back without saving (same-tab navigation replaced the chat).
  const back = document.createElement("button");
  back.className = "secondary";
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));
  $("actions").append(back);

  // A post-claim handoff from the signup-first join (payload.auto): the tab
  // signed in at home moments ago, so try the live-session fast path without
  // a tap. Auto NEVER runs a ceremony and never skips the replace guard — if
  // the session can't complete the save silently, the normal card stands and
  // the buttons above do their usual work.
  if (payload.auto) {
    disable();
    // 🤖 The silent save keeps the one-moment face up instead of the card —
    // mid-join, a "Keep your access" card that then vanishes by itself reads
    // as a glitch. Only a save that CAN'T complete silently shows the card.
    $("enroll-wait-msg").textContent = "Saving your access…";
    $("status").classList.add("hidden"); // the face speaks for the save
    trySessionReuse()
      .then((done) => { if (!done) { showBody(); afterReuseFailed(); } })
      .catch((e) => { showBody(); onError(e, "signin"); });
  }
}
if (bootShowsCard({ hasPayload: !!payload, auto: !!(payload && payload.auto) })) showBody();
