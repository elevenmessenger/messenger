// The home landing page: every sign-in method is a door into the same
// anonymous account, and the card composes itself per browser (#1112, as
// revised by Paul 2026-07-19): exactly ONE door — the last-used method when
// this browser holds one, else the platform default — then a quiet "Other
// ways to sign in" link to the all-ways step, which lists every door
// (email included; nothing else ever sits on the main card). Apple and
// email are find-or-create (one button resolves your account or mints it,
// no sign-in vs sign-up split).
// Create-a-passkey appears only after a failed ceremony (the #newhere
// explainer — a cancelled prompt and a missing credential are deliberately
// indistinguishable, NotAllowedError either way, so the failure moment serves
// both readings). All crypto is client-side (crypto.js); the WebAuthn
// ceremonies + blob I/O live in backup-core.js. Status renders inline —
// never a toast.
//
// The identity-vs-key split, made visible: an Apple or email sign-in proves
// who you are (siwa.go / email.go answer with a device link token, exactly
// like a passkey ceremony) but can never decrypt anything by itself.
// 🤖 The KEY lives on your devices (devicekey.js, rung 1 of the recovery
// ladder): a browser that has opened the vault once keeps its own wrap of
// the DEK, so an anchor sign-in there — or a cold open on the stay-signed-in
// token — lands UNLOCKED. A fresh account via any door mints the DEK right
// here and wraps it to this browser; a passkey is an optional extra way to
// unlock, never required. Only a browser with no wrap yet lands sealed.
// "Sign in" is the friendly name for unlocking the encrypted key vault; the
// server only ever holds opaque ciphertext, never a usable key.

import {
  generateDEK, exportDEK, importDEK, sealBlob, unpackBlob, openBlob, rekeyEnvelope,
} from "/static/crypto.js";
import {
  DEVICE_PREFIX, MAX_DEVICE_WRAPS, ensureDevice, loadDevice, forgetDevice, trustDEK,
  unlockWithDevice, wrapDEKForDevice, withDeviceWrap, deviceEntryOf, deviceWrapCount,
  mergeDeviceMeta, pruneDeviceMeta, askToKeepStorage, isTombstoned, withoutTombstone,
  mergeTombstones, reconcileTombstones, deviceRevokeKey, deviceSessionTag,
} from "/static/devicekey.js";
import {
  apiJSON, beginLogin, beginRegister, fetchBlob, putBlob, onSessionRemoved, checkRemoved,
} from "/static/backup-core.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import { mergeRemoved, spaceLabel, spaceName } from "/static/serverlist.js";
import {
  JOIN_RETURN_KEY, joinReturnStatus, joinSwitched, cleanPersonName, cleanNote,
} from "/static/joinreturn.js";
import {
  PENDING_KEYS_KEY, pendingKeysRecord, pendingKeysFor, forgetRemovedSession, REMOVED_NOTE_KEY,
} from "/static/sessionreuse.js";
import { startHomeLoader, finishHomeLoader } from "/static/bootscene.js";
import { refreshApprovalPush, disableApprovalPush } from "/static/homepush.js";
import {
  state, joinSeenHere, SPACE_INVITE_KEY, vault, dekKey, device, spacesEnabled, spaceInvite,
  spaceInviteOpened, provisioned, billingTiers, upgradedHost, paidCreateSession, paidCreateRegion,
  upgradeLinkHost, claimLinkHost, joinDeclined, lapsedJoin, paintedJoinURL, joinNameAnon, setVault,
  setDekKey, setDevice, setSpacesEnabled, setSpaceInvite, setSpaceInviteOpened, setProvisioned,
  setBillingEnabled, setBillingTiers, setUpgradedHost, setPaidCreateSession, setPaidCreateRegion,
  setUpgradeLinkHost, setJoinProfile, setLoginBegin, METHOD_SCREENS, setAnchors, pendingIntent,
  setPendingIntent, passkeyFlavour, setPasskeyFlavour, livePasskeys, combine, setCombine, OIDC_WEB,
  registerBegin, setRegisterBegin,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import {
  closeEmailDoor, closeOtherWays, composeCard, createPasskey, engageSiwaCover, enterAnchorSession,
  everSignedIn, finishEmailLink, finishOidc, finishOidcLink, finishOidcMergeProve, finishSiwa,
  finishSiwaLink, finishSiwaMergeProve, markSignedIn, openEmailDoor, openOtherWays,
  releaseApplePending, resetEmailDoor, resetOtherWays, revealNewhere, sendEmailCode,
  setSignedOutBusy, showSealedVault, showVaultIfVisible, signIn, startAppleSignIn, startOidcSignIn,
  verifyEmailCode,
} from "/static/homedoors.js";
import {
  acceptJoinSwitch, closeJoinMenu, closeJoinStep, consumeJoinReturn, declineJoinSwitch,
  ensureVaultKeyForJoin, goSignInElsewhere, hideJoinSteps, joinContext, joinLapsed, joinLapsedLine,
  joinMenuOpen, joinReturnURL, joinTakenElsewhere, openJoinMenu, openJoinStep, renderJoinCard,
  setJoinMenuPointerOpen, showJoinSwitch, takeJoinHere,
} from "/static/homeinvites.js";
import {
  backToMethodsList, cemailSend, cemailVerify, closeMethods, confirmMethodsApple,
  confirmMethodsEmail, confirmMethodsOidc, confirmMethodsPasskey, dropProof, freshProof,
  freshProofFor, loadAnchors, methodAdded, methodLabel, noteProof, openMethods,
  openMethodsConfirmStep, refreshLivePasskeys, resetMethodsSteps, resumeIntent, setArmedRemove,
  showMethodsScreen,
} from "/static/homemethods.js";
import {
  addPasskeyCeremony, finishEmailAdd, methodsEmailSend, methodsEmailVerify, openMethodsEmailStep,
  openMethodsPasskeyStep, startAddApple, startAddEmail, startAddGoogle, startAddOidc,
  startAddPasskey,
} from "/static/homeaddmethod.js";
import {
  combineAppleProve, combineCodeVerify, combineFinish, combineRequestCode, combineSkip,
  combineSkipYes, combineStatus, combineUnlock, combineVaultStage, kindGlyph, openCombineStep,
} from "/static/homecombine.js";
import {
  reset as resetDevices, NUDGE_SNOOZE_MS, ap, nd, apSet, approveNow, approverSecondary, canApprove,
  cancelNewDevice, closeDevices, devicesStatus, ndSet, openDevices, paintApprover, paintNewDevice,
  paintUnlockNudge, renderDevices, reviewApproval, scheduleInbox, startAddUnlock, startApproval,
  startSignOut, turnOffPush, turnOnPush,
} from "/static/homedevices.js";
import {
  reset as resetPhrase, accountHasPhrase, canMakePhrase, closePhraseMake, closePhraseStep,
  closeSealedPhrase, ensureAnchorsFresh, leavePasskeyStep, mountPhraseEntryOnce, openConfirmPhrase,
  openPhraseStep, openSealedPhrase, resetPhraseStep, serverHasPhrase, startPhrase,
} from "/static/homephrase.js";
import {
  claimPaidCreate, claimedSessions, closeClaim, closeCreate, closeUpgrade, consumeClaimLink,
  consumeMakePhraseLink, openCreate, openPortal, openUpgrade, pendingCreateMarker, tierName,
} from "/static/homebilling.js";
import {
  renderSpaceList, archiveScreen, clearUndo, emptyLine, twinDetail, detailLine, persistVault,
} from "/static/homespaces.js";

// 🤖 The behaviours split-out modules call back into (homeverbs.js). Function
// declarations hoist, so registering here, before anything runs, is safe.
Object.assign(verbs, {
  showVault, hideVault, persistVault, vaultStatus, saveVault, prefetchLogin,
  noteProof, emptyLine, twinDetail, detailLine, clearUndo,
  fmtBytes, openPortal, openUpgrade, persistedSession, setSignedOutBusy, setStatus, signIn, tierName,
  canMakePhrase, ensureAnchorsFresh, serverHasPhrase, startPhrase, dropSpaceInvite,
  adoptDEK, backToMethodsList, devicesStatus, ensureDeviceWrap, freshProof, freshProofFor, loadAnchors, markSignedIn, methodLabel, openDevices,
  openMethodsConfirmStep, openOtherWays, openWithThisDevice, paintNewDevice, persistSession, renderDevices, resetOtherWays, resumeIntent, showMethodsScreen, showSealedVault, showVaultIfVisible, startFreshVault,
  closeAccountMenu, deviceRemoved, ensureVaultKeyForJoin, joinReturnURL, methodAdded, signOutWithBeat, startAddPasskey,
  startAppleSignIn, startOidcSignIn, removeKeyEntry, stashPendingKeys, combineFinish, combineStatus,
  finishEmailAdd, kindGlyph, openMethodsEmailStep, openMethodsPasskeyStep, startAddApple,
  startAddEmail, startAddGoogle, startAddOidc,
  hideJoinSteps, joinLapsedLine, prefetchRegister, takeJoinHere, onSignInError,
});

// ---- session state ----------------------------------------------------------
// The session bindings (state, vault, dekKey, device) live in homestate.js,
// with the boot- and link-derived flags; whole-binding writes go through its
// setters (docs/home-modules.md).

// The persisted session, two localStorage keys: home_session (JSON {token,
// method}) and home_session_expires (plain epoch-ms, a separate key so the
// inline pre-paint gate can check it without JSON parsing). The expiry ROLLS:
// any boot that accepts the session re-persists, buying another 30 days.
const SESSION_TTL_MS = 30 * 24 * 60 * 60 * 1000;

function persistSession(token, method) {
  try {
    localStorage.setItem("home_session", JSON.stringify({ token, method }));
    localStorage.setItem("home_session_expires", String(Date.now() + SESSION_TTL_MS));
  } catch { /* private mode — the sign-in stays tab-only, as before */ }
}

function clearPersistedSession() {
  try {
    localStorage.removeItem("home_session");
    localStorage.removeItem("home_session_expires");
  } catch { /* nothing to clear */ }
}

// persistedSession reads the stored {token, method} while it's still live —
// null when absent, expired, or unreadable. Pure read; the boot path bumps
// the expiry only once the token has actually been accepted.
function persistedSession() {
  try {
    const exp = Number(localStorage.getItem("home_session_expires") || "");
    const s = JSON.parse(localStorage.getItem("home_session") || "null");
    return s && s.token && exp > Date.now() ? s : null;
  } catch { return null; }
}

// ---- tiny DOM helpers ---------------------------------------------------------

const $ = (id) => document.getElementById(id);

function setStatus(msg, kind) {
  const el = $("status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
function vaultStatus(msg, kind) {
  const el = $("vault-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// hostOf is a saved url's host, tolerant of a non-URL value — the KEY the
// provisioner's ledger and billing calls use. 🤖 Never a label: a space goes
// by its name on screen (labelOf → serverlist.js spaceLabel), not its address.
function hostOf(url) { try { return new URL(url).host; } catch { return url || ""; } }
const labelOf = spaceLabel;

// fmtBytes renders a storage reading for members: decimal units (matching how
// storage is priced), one decimal for GB, whole numbers below.
function fmtBytes(n) {
  if (n >= 1e9) return (n / 1e9).toFixed(1).replace(/\.0$/, "") + " GB";
  if (n >= 1e6) return Math.round(n / 1e6) + " MB";
  return "<1 MB";
}


function dropSpaceInvite() {
  setSpaceInvite(null);
  try { sessionStorage.removeItem(SPACE_INVITE_KEY); } catch { /* gone with the tab */ }
  document.querySelector("main.card").classList.remove("space-inviting");
}
// provisioned / billing / the upgrade, claim, phrase and join links: parsed at
// load in homestate.js; written here through its setters.
// The pending join and the trip back (joinContext … consumeJoinReturn): homeinvites.js.

// Ceremony options are pre-fetched so the button click reaches
// navigator.credentials.* synchronously — Safari drops the user activation
// across an intervening network await and rejects with NotAllowedError.
function prefetchLogin() {
  beginLogin().then((v) => { setLoginBegin(v); }).catch(() => { setLoginBegin(null); });
}
// (registerBegin lives in homestate.js.)
function prefetchRegister() {
  if (registerBegin) return;
  beginRegister().then((v) => { setRegisterBegin(v); }).catch(() => { setRegisterBegin(null); });
}

// ---- blob save ----------------------------------------------------------------

// saveVault seals the current vault and PUTs it, retrying once on a version
// race (re-fetch, re-apply our object over the merge base, re-seal). The list
// is tiny, so last-writer-wins per entry is fine at this stage.
async function saveVault() {
  // 🤖 Never write a vault nothing can open: a keys map with no entries
  // would strand the spaces behind a DEK that lives only in this tab.
  if (!dekKey || !Object.keys(vault.keys || {}).length) {
    throw new Error("This browser can’t keep your spaces safe here — add a way to unlock them first.");
  }
  for (let attempt = 0; attempt < 2; attempt++) {
    vault.obj = pruneDeviceMeta(vault.obj, vault.keys); // labels follow the wraps
    const sealed = await sealBlob(vault.obj, dekKey, vault.keys);
    const v = await putBlob(state.token, sealed, vault.version);
    if (v !== null) {
      vault.version = v;
      return;
    }
    const cur = await fetchBlob(state.token);
    if (!cur) throw new Error("backup disappeared");
    const opened = await openBlob(cur.bytes, dekKey);
    const merged = new Map(opened.obj.servers.map((s) => [s.url, s]));
    for (const s of vault.obj.servers) merged.set(s.url, s);
    // Tombstones union newest-per-url, except where OUR list still holds the
    // entry — this page's list is the user's current intent, so a removal that
    // raced in from elsewhere loses to it (and an entry we just deleted here
    // keeps its tombstone and wins over the other writer's copy).
    const removed = mergeRemoved(opened.obj.removed, vault.obj.removed)
      .filter((t) => !vault.obj.servers.some((s) => s.url === t.url));
    // Method labels merge the same way: the other writer's base, ours
    // overlaid (last-writer-wins per key; a raced deletion may resurrect a
    // label — they're a nicety, that's fine at this stage).
    const methods = { ...(opened.obj.methods || {}), ...(vault.obj.methods || {}) };
    const obj = {
      ...opened.obj,
      servers: [...merged.values()].filter((s) => !removed.some((t) => t.url === s.url)),
    };
    if (removed.length) obj.removed = removed; else delete obj.removed;
    if (Object.keys(methods).length) obj.methods = methods; else delete obj.methods;
    // 🤖 The keys map is theirs (a removal elsewhere must stick), except
    // this browser's own wrap, which only this browser adds or retires.
    const keys = { ...opened.keys };
    const mine = deviceEntryOf(vault.keys, device);
    if (mine) keys[DEVICE_PREFIX + device.id] = mine;
    const devices = mergeDeviceMeta(opened.obj, vault.obj, keys);
    if (devices) obj.devices = devices; else delete obj.devices;
    // 🤖 Device removals made on either side stick: tombstones union, and a
    // removed device's wrap never rides back in through the merge — this
    // browser's own included (then it's the one that was removed).
    const tombs = mergeTombstones(opened.obj, vault.obj);
    if (Object.keys(tombs).length) obj.removedDevices = tombs; else delete obj.removedDevices;
    const settled = reconcileTombstones({ obj, keys });
    setVault({ obj: settled.obj, keys: settled.keys, version: cur.version });
    if (device && isTombstoned(vault.obj, device.id)) {
      deviceRemoved();
      throw removedError();
    }
    if (!Object.keys(vault.keys).length) throw new Error("could not save — nothing could open the list");
  }
  throw new Error("could not save after retry");
}

// ---- the device-held key (🤖 rung 1 — devicekey.js) -----------------------------

// adoptDEK is every LEGITIMATE arrival of the DEK in this tab: minted here,
// opened by a passkey, restored from this tab's own session, or (the
// approve-from-device rung) handed over after a code check. Only these
// teach this browser's key to trust a DEK — a device wrap that unwraps to
// anything else is refused (devicekey.js header).
async function adoptDEK(dek) {
  setDekKey(dek);
  state.dek = await exportDEK(dek);
  setDevice(device || await ensureDevice());
  await trustDEK(device, dek);
}

// stashPendingKeys parks an UNSAVED vault's wrapped keys (ciphertext only,
// pinned to this tab's DEK — sessionreuse.js § PENDING_KEYS_KEY) for the
// enrolment page: the first blob is written there, and it must carry every
// way in this tab already minted — a passkey's wrap included.
function stashPendingKeys() {
  try {
    if (vault && vault.version === "0" && state.dek && Object.keys(vault.keys || {}).length) {
      sessionStorage.setItem(PENDING_KEYS_KEY, pendingKeysRecord(state.dek, vault.keys));
    } else {
      sessionStorage.removeItem(PENDING_KEYS_KEY);
    }
  } catch { /* no storage — enrolment wraps this browser only */ }
}

// ensureDeviceWrap makes sure this browser's own wrap is in the vault (and
// that this browser trusts the tab's DEK) — quietly, never blocking the list: an unsaved vault just carries it in
// memory (and the pending stash); a saved one is re-sealed and saved. The
// cap refuses rather than evicts (devicekey.js MAX_DEVICE_WRAPS).
// 🤖 `explicit` marks an unlock a person just did here (a key in a
// password manager, an approval from another device): only that may bring
// back a browser that was removed in "Your devices". An automatic re-add —
// this tab's cached session, a cold open — that finds this browser's
// tombstone signs it out instead (deviceRemoved).
async function ensureDeviceWrap({ explicit = false } = {}) {
  if (!vault || !dekKey) return;
  setDevice(device || await ensureDevice());
  if (device) {
    const removedHere = isTombstoned(vault.obj, device.id);
    if (removedHere && !explicit) { deviceRemoved(); return; }
    if (removedHere) vault.obj = withoutTombstone(vault.obj, device.id);
    // Every caller holds dekKey legitimately (adoptDEK's list, or this
    // tab's own session) — so this browser may trust it from now on.
    await trustDEK(device, dekKey);
    const have = deviceEntryOf(vault.keys, device);
    const named = !!(vault.obj.devices && vault.obj.devices[device.id]);
    // A wrap with no label yet (minted on the enrolment page, or before a
    // reload) just gains its label; a missing wrap is minted, under the cap.
    // Coming back from a removal always re-stamps `added`, so the old
    // tombstone (still in other writers' copies) is outlived for good.
    if ((!(have && named) || removedHere) && (have || deviceWrapCount(vault.keys) < MAX_DEVICE_WRAPS)) {
      const wrap = have || await wrapDEKForDevice(dekKey, device.pub);
      const next = withDeviceWrap(vault, { id: device.id, label: device.label, pub: device.pub, added: Date.now() }, wrap);
      vault.obj = next.obj;
      vault.keys = next.keys;
      if (vault.version !== "0") {
        try { await saveVault(); } catch { /* the next unlock here retries */ }
      }
    }
    bindThisDevice();
    askToKeepStorage(); // also for devices minted before the ask existed
  }
  stashPendingKeys();
}

// 🤖 bindThisDevice tells home which device this session belongs to — an
// opaque tag only a DEK holder can derive (devicekey.js deviceSessionTag;
// home/devicesessions.go) — so removing this browser elsewhere signs it
// out. Once per session token; quiet and best effort (the next unlock
// retries). Only a browser whose own wrap is in a SAVED vault binds: that's
// what "Your devices" lists.
async function bindThisDevice() {
  if (!state.token || !dekKey || !device || !vault || vault.version === "0") return;
  if (!deviceEntryOf(vault.keys, device)) return;
  // 🤖 An unlocked landing also keeps this browser's approval-push
  // registration alive at home, if it has one (homepush.js; at most daily).
  refreshApprovalPush(state.token);
  try {
    const tag = await deviceSessionTag(await deviceRevokeKey(dekKey, device.id));
    if (sessionStorage.getItem("home_bound") === tag) return;
    const r = await fetch("/api/device-session", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ tag }),
    });
    checkRemoved(r);
    if (r.ok) sessionStorage.setItem("home_bound", tag);
  } catch { /* removed (already handled) or offline — the next unlock retries */ }
}

// 🤖 deviceRemoved: this browser was removed in "Your devices" — home said
// so (a 401 marked removed), or the vault's tombstone did. Forget everything
// that let it in — the device key, the DEK, the session — and land on the
// doors saying why. The spaces' own tabs aren't touched: they keep working
// until they're signed out there, and the copy says so.
const REMOVED_COPY = "This browser was removed from your Eleven account. To open your spaces here again, sign in and approve it from a device you already use. Spaces already open in this browser keep working until you sign out of them.";
let removing = false;
function deviceRemoved() {
  if (removing) return;
  removing = true;
  setDevice(null);
  forgetDevice().catch(() => {});
  forgetRemovedSession(sessionStorage, localStorage);
  try {
    signOut({ removed: true });
  } finally {
    removing = false;
  }
}
onSessionRemoved(deviceRemoved);

function removedError() {
  const e = new Error("This browser was removed from your Eleven account.");
  e.removed = true;
  return e;
}

// openWithThisDevice tries this browser's wrap on a fetched blob; true once
// the vault is open (and the tab holds the DEK), false to stay sealed.
async function openWithThisDevice(got) {
  setDevice(device || await loadDevice());
  if (!device) return false;
  const dek = await unlockWithDevice(unpackBlob(got.bytes).keys, device);
  if (!dek) return false;
  let opened;
  try { opened = await openBlob(got.bytes, dek); } catch { return false; }
  setDekKey(dek);
  state.dek = await exportDEK(dek);
  setVault({ obj: opened.obj, keys: opened.keys, version: got.version });
  bindThisDevice(); // 🤖 a fresh sign-in's session joins this device's tag
  return true;
}

// startFreshVault begins an account's first (unsaved) vault: a new DEK,
// wrapped to this browser plus whatever makeKeys adds (a new passkey's
// wrap). Nothing is written until the first space enrols — blob-existence
// stays the server's creation-eligibility gate (see createPasskey). No
// device key AND no other wrap (IndexedDB blocked, anchor sign-in) keeps
// the old behaviour: no DEK at all, so nothing can ever seal a vault that
// nothing could open again.
async function startFreshVault(makeKeys) {
  const dek = await generateDEK();
  const keys = makeKeys ? await makeKeys(dek) : {};
  setDevice(device || await ensureDevice());
  if (!device && !Object.keys(keys).length) {
    setDekKey(null);
    try { sessionStorage.removeItem("home_dek"); } catch { /* nothing stored */ }
    setVault({ obj: { v: 1, servers: [] }, keys: {}, version: "0" });
    stashPendingKeys();
    return;
  }
  await adoptDEK(dek);
  setVault({ obj: { v: 1, servers: [] }, keys, version: "0" });
  await ensureDeviceWrap();
}

// removeKeyEntry drops one wrap from the stored blob's header — no DEK
// needed (rekeyEnvelope reuses the body byte-for-byte), so sign-out can do
// it from a sealed tab too. It never removes the LAST way in: a vault with
// an empty keys map can't be opened by anyone, ever. Returns the new
// { bytes, keys, version }, or null when there was nothing to do.
async function removeKeyEntry(token, name) {
  for (let attempt = 0; attempt < 2; attempt++) {
    const got = await fetchBlob(token);
    if (!got) return null;
    const { keys } = unpackBlob(got.bytes);
    if (!(name in keys) || Object.keys(keys).length < 2) return null;
    const next = { ...keys };
    delete next[name];
    const bytes = rekeyEnvelope(got.bytes, next);
    const v = await putBlob(token, bytes, got.version);
    if (v !== null) return { bytes, keys: next, version: v };
  }
  throw new Error("could not save after retry");
}

// ---- sign in; the card algorithm; create a sign-in; Apple + email; the OIDC
// doors; the all-ways step: homedoors.js ----------------------------------------

// ---- sign-in-first invites: homeinvites.js -----------------------------------

// ---- sign out -----------------------------------------------------------------

// signOut forgets this browser's session — the tab's token and DEK, and the
// persisted stay-signed-in token — and returns to the signed-out landing. It
// doesn't revoke the passkey or touch the backup: signing back in is one tap.
// (Revoking a device is a separate, ceremony-gated action.) The #1112
// last-used marker deliberately survives: a returning person is still
// returning.
function signOut({ removed = false } = {}) {
  // 🤖 Signing out retires this browser as a way to unlock: its device key
  // is deleted and its wrap leaves the blob. Best effort and never
  // blocking — the header-only removal needs no DEK (removeKeyEntry), and a
  // failed write just leaves a wrap nothing can open any more (the private
  // key is gone), which the next unlock elsewhere prunes from the list.
  // Removed elsewhere (deviceRemoved): the wrap is already gone and the
  // token is dead, so there's nothing to retire — just forget.
  const retiringToken = removed ? "" : state.token;
  const known = device;
  setDevice(null);
  (async () => {
    const rec = known || await loadDevice();
    await forgetDevice(); // first: nothing below may delay forgetting the key
    // 🤖 No more approval pushes here (homepush.js) — home forgets this
    // browser's registration (a removal's revocation already did). Runs
    // beside the wrap retirement, never in front of it.
    disableApprovalPush(retiringToken).catch(() => {});
    if (retiringToken && rec) await removeKeyEntry(retiringToken, DEVICE_PREFIX + rec.id);
  })().catch(() => {});
  sessionStorage.removeItem("home_bound");
  sessionStorage.removeItem("home_token");
  sessionStorage.removeItem("home_dek");
  sessionStorage.removeItem("home_cred");
  sessionStorage.removeItem(PENDING_KEYS_KEY);
  clearPersistedSession();
  setVault(null);
  setDekKey(null);
  setProvisioned(null); // the ledger read is per-sign-in
  hideVault();
  $("create").classList.add("hidden");
  $("upgrade").classList.add("hidden");
  $("claim").classList.add("hidden");
  $("archive").classList.add("hidden");
  for (const s of METHOD_SCREENS) $(s).classList.add("hidden");
  $("devices").classList.add("hidden");
  $("unlock-nudge").classList.add("hidden");
  $("signout-guard").classList.add("hidden");
  $("phrase-make").classList.add("hidden");
  $("phrase-covered").classList.add("hidden");
  $("phrase-card").replaceChildren();
  resetPhrase(); // homephrase.js: the phrase field, its account tag, sealedInfo, the armed removal
  resetDevices(removed); // homedevices.js: the armed removal, a live request, both polls
  resetMethodsSteps();
  setPendingIntent(null);
  setCombine(null);
  setAnchors(null);
  setArmedRemove("");
  dropProof(); // proofs are per-person, never per-browser
  archiveScreen?.reset();
  clearUndo();
  $("spaces").textContent = "";
  $("vault-sealed").classList.add("hidden");
  hideJoinSteps();
  $("signed-out").classList.remove("hidden");
  $("newhere").classList.add("hidden"); // fresh signed-out state, no stale explainer
  resetEmailDoor(); // back to the doors, address step ready for next time
  resetOtherWays();
  composeCard(); // the last-used marker survives sign-out and may have moved the primary
  $("reassure").classList.remove("hidden");
  setSignedOutBusy(false);
  if (removed) {
    try { localStorage.removeItem(REMOVED_NOTE_KEY); } catch { /* shown now either way */ }
    setStatus(REMOVED_COPY, "");
  } else {
    setStatus("Signed out.", "");
  }
  prefetchLogin(); // ready a fresh ceremony for the next sign-in
}

// ---- the account menu (issue #1098's single control) ---------------------------

// One kebab in the vault header collects everything about the account itself:
// "Sign-in options" (the methods step family below) and Sign out;
// account-merge joins it later (#1098's next slice).
// Menu semantics by hand: focus lands on the first item on open and returns
// to the kebab on close; Escape and click-outside both close.
function accountMenuOpen() {
  return !$("account-menu").classList.contains("hidden");
}

// A pointerdown on the kebab marks the NEXT open as pointer-born: focus
// still moves into the menu (menu semantics), but the ring stays keyboard-
// only — Chrome's focus-visible heuristic treats script focus as keyboard
// and over-eagerly ringed mouse opens (Paul's catch).
let kebabPointerOpen = false;
function openAccountMenu() {
  $("account-menu").classList.toggle("pointer-open", kebabPointerOpen);
  kebabPointerOpen = false;
  $("account-menu").classList.remove("hidden");
  $("account-menu-btn").setAttribute("aria-expanded", "true");
  $("account-menu").querySelector('[role="menuitem"]').focus();
  addEventListener("pointerdown", accountMenuOutside, true);
  addEventListener("keydown", accountMenuKey, true);
}

// close(refocus): refocus only for keyboard paths (Escape, the kebab toggle) —
// a click elsewhere shouldn't yank focus back to the header.
function closeAccountMenu(refocus) {
  if (!accountMenuOpen()) return;
  $("account-menu").classList.add("hidden");
  $("account-menu-btn").setAttribute("aria-expanded", "false");
  removeEventListener("pointerdown", accountMenuOutside, true);
  removeEventListener("keydown", accountMenuKey, true);
  if (refocus) $("account-menu-btn").focus();
}

function accountMenuOutside(e) {
  if (!e.target.closest || !e.target.closest(".kebab-wrap")) closeAccountMenu(false);
}

function accountMenuKey(e) {
  if (e.key === "Escape") { e.preventDefault(); closeAccountMenu(true); }
}

// ---- your devices; approve from a device you already use: homedevices.js ----

// ---- sign-in options, method labels, the confirm step: homemethods.js -------
// ---- the add steps: homeaddmethod.js ------------------------------------------
// ---- combine your accounts: homecombine.js ------------------------------------

// ---- phrase sign-in (door, sealed card, confirm rung, make card, Ways to
// unlock): homephrase.js --------------------------------------------------------

// ---- spaces list --------------------------------------------------------------

// hideVault parks the spaces screen for a sibling screen (or sign-out). The
// siwa-arrival class comes off HERE, under display:none where it's free —
// removing it while the vault is visible changes the computed animation-name
// back to .screen's, and a changed name RESTARTS the entry animation on an
// already-visible card (Paul's after-flash). An open account menu doesn't
// survive the screen either.
function hideVault() {
  closeAccountMenu(false);
  $("vault").classList.add("hidden");
  $("vault").classList.remove("arrive");
}

// Creating a space is for people already IN one: the + hides until the
// decrypted vault actually holds a space entry (an empty account's + only
// invited the server's 403 dead-end — creation is gated to members, and the
// sealed and empty states both hide it). The server enforces the same
// boundary on POST /api/spaces.
function canCreateSpace() {
  return spacesEnabled && !!(vault && (vault.obj.servers || []).length);
}

function showVault() {
  if (consumeJoinReturn()) return; // pre-join sign-in: back to the join page, not the list
  // 🤖 …or, when that return ran past its hour, one line saying how to
  // finish — never a silent plain list (lapsedJoin).
  if (lapsedJoin) setStatus(joinLapsedLine(), "error");
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor(); // arriving from the email door hides it
  resetOtherWays(); // …and from the all-ways step likewise
  resetPhraseStep(); // 🤖 …and from the phrase door
  $("phrase-make").classList.add("hidden");
  $("create").classList.add("hidden");
  $("archive").classList.add("hidden");
  $("vault-sealed").classList.add("hidden");
  $("devices").classList.add("hidden");
  $("vault").classList.remove("hidden");
  $("open-create").classList.toggle("hidden", !canCreateSpace()); // the + to create
  paintUnlockNudge();
  if (livePasskeys === null) refreshLivePasskeys().then(paintUnlockNudge);
  paintApprover();
  if (ap.phase === "idle") scheduleInbox(0); // look for a browser asking to be approved

  renderSpaceList(); // homespaces.js: search, Starred/More, rows, the archive foot

  // The ledger read behind the Upgrade affordance — lazy, once per sign-in.
  if (spacesEnabled && provisioned === null && state.token) refreshProvisioned();

  // Back from a pay-first checkout — or a marker parked by a tab that closed
  // on Stripe's page: claim the space into existence. Once per session id per
  // page life (the error pane's Try again drives retries); the claim itself
  // is idempotent downstream, so a duplicate is harmless.
  {
    const marker = pendingCreateMarker();
    const session = paidCreateSession || (marker && marker.session) || "";
    const region = paidCreateRegion || (marker && marker.region) || "";
    setPaidCreateSession("");
    setPaidCreateRegion("");
    if (state.token && session && !claimedSessions.has(session)) {
      claimedSessions.add(session);
      claimPaidCreate(session, region);
      return; // the claim owns the screen now
    }
  }

  // Back from a completed checkout: thank inline, then re-read the ledger a few
  // seconds later — the webhook that flips the badge can lag the redirect.
  if (upgradedHost) {
    // By name when the space is on this list; never the bare address.
    const up = (vault.obj.servers || []).find((sv) => hostOf(sv.url).toLowerCase() === upgradedHost.toLowerCase());
    const upName = up ? spaceName(up) : "";
    vaultStatus("Payment received — " + (upName || "your space") + " is upgraded. Thank you!", "ok");
    setUpgradedHost("");
    setTimeout(() => { setProvisioned(null); if (vault && !$("vault").classList.contains("hidden")) showVault(); }, 5000);
  }

  // A pending #claim=<host> deep link resumes here, the first vault render
  // after sign-in — it needs only the account, not the provisioner ledger.
  const claiming = !!claimLinkHost;
  consumeClaimLink();
  if (!claiming) consumeMakePhraseLink(); // 🤖 one deep link per render
  // 🤖 Signed in with a space invite in hand: the create is the next step,
  // once (Back from it lands on the list like any create).
  if (spaceInvite && !spaceInviteOpened && !claiming) {
    setSpaceInviteOpened(true);
    openCreate();
  }
}

// 🤖 paintSpaceInvite: the signed-out card for /s/<code> — who it's for (when
// the link names them), what Eleven is, and the doors below as usual.
// Checked first: a dead invite says so here, before anyone signs in for it.
async function paintSpaceInvite() {
  if (!spaceInvite || joinContext()) return;
  let check = null;
  try { check = await (await fetch("/api/space-invites/" + encodeURIComponent(spaceInvite.code))).json(); } catch { /* offline: try at create */ }
  if (check && !check.ok) {
    dropSpaceInvite();
    setStatus(check.reason === "expired"
      ? "This space invite has expired. Ask whoever sent it for a new one."
      : check.reason === "unavailable"
        ? "This home server doesn't create spaces."
        : "That space invite link isn't valid. Ask whoever sent it for a new one.", "error");
    return;
  }
  document.querySelector("main.card").classList.add("space-inviting");
  $("join-head").classList.remove("hidden");
  $("join-title").textContent = spaceInvite.name
    ? "Hi " + spaceInvite.name + ", you're invited to start a space"
    : "You're invited to start a space";
  $("join-sub").textContent = "A private group chat for your people, locked with a key only your members hold. Free, with no ads. Sign in to make yours.";
  $("join-sub").classList.remove("hidden");
  $("demo-offer").classList.add("hidden");
}

// refreshProvisioned learns which spaces this account created and their
// entitlement (the provisioner's ledger, via home). No answer just means no
// Upgrade affordance — the list renders fine without it.
function refreshProvisioned() {
  setProvisioned({}); // in flight — re-renders don't refetch
  apiJSON("/api/spaces", { headers: { Authorization: "Bearer " + state.token } })
    .then((r) => {
      setBillingTiers((r.billing && r.billing.tiers) || []);
      setBillingEnabled(billingTiers.length > 0);
      setProvisioned({});
      for (const sp of r.spaces || []) provisioned[sp.host] = sp;
      if (vault && !$("vault").classList.contains("hidden")) showVault();
      consumeUpgradeLink();
    })
    .catch(() => { /* ledger unreachable — render without the affordance */ });
}

// consumeUpgradeLink honours a #upgrade=<host> deep link (the space menu's
// Upgrade entry) once the ledger is in: opens the tier picker for that space
// if it's this account's and still free. Cleared either way, so a stale
// fragment can't re-fire the sheet on later renders.
function consumeUpgradeLink() {
  if (!upgradeLinkHost || !vault) return;
  const target = upgradeLinkHost;
  setUpgradeLinkHost("");
  history.replaceState(null, "", location.pathname + location.search);
  const s = (vault.obj.servers || []).find((sv) => {
    try { return new URL(sv.url).host.toLowerCase() === target; } catch { return false; }
  });
  const ledger = provisioned && provisioned[target];
  if (s && ledger && ledger.entitlement !== "paid") openUpgrade(s, true);
}

// ---- archive: undo banner + entry point; drag to reorder: homespaces.js ----

// ---- upgrade, claim, create, the pay-first claim: homebilling.js ------------

// ---- archive: list, unarchive, permanent delete: homespaces.js (the lazy
// loader) and homearchive.js (the screen).

// ---- wiring -------------------------------------------------------------------

function onSignInError(err) {
  // A friendly, specific line for what went wrong (ceremony-errors.js), with
  // the technical crumb parenthesised — it might just be the wrong passkey.
  // ANY failure or cancel reveals #newhere, the one place the create path
  // lives now: a cancelled prompt and a missing credential are deliberately
  // indistinguishable (NotAllowedError either way), so the explainer serves
  // both readings and only then offers "Create your passkey". It shows on
  // whichever surface ran the ceremony (main card or all-ways).
  setStatus(formatCeremonyError(err, "signin"), "error");
  revealNewhere();
  prefetchRegister(); // ready the create ceremony in case they're new
  setSignedOutBusy(false);
  prefetchLogin(); // options were spent — refresh for a retry
}

const onCreatePasskeyError = (err) => {
  setStatus(formatCeremonyError(err, "create"), "error");
  setSignedOutBusy(false);
};

// Arriving from a demo banner's "Keep this space" while signed out: say why
// you're looking at a sign-in page. The fragment waits; the claim screen
// opens on the first vault render after sign-in (or after creating one).
if (claimLinkHost && !(state.token && state.dek)) {
  setStatus("Sign in to keep your demo space.", "");
}

// Arriving from a space's invite link while signed out: the join card —
// "Join <name>", where it leads (by name; the address only for a space outside
// Eleven's own hosting — the display half of the redirect guard), and the "…"
// menu (renderJoinCard).
if (joinReturnURL()) renderJoinCard();
// 🤖 …or from an operator's space invite (/s/<code>): the "start a space" card.
else if (spaceInvite) paintSpaceInvite();

if (window.PublicKeyCredential) {
  // The passkey controls get pre-fetched ceremony options, so a click reaches
  // navigator.credentials.* inside the gesture (Safari activation). A browser
  // without WebAuthn keeps those controls off (setSignedOutBusy) — the Apple
  // and email doors still work.
  prefetchLogin();
  prefetchRegister();
}
composeCard(); // the #1112 card: one primary door, email beneath, the other-ways link
setSignedOutBusy(false); // paints the no-WebAuthn disable onto the passkey controls
$("signin").addEventListener("click", () => signIn().catch(onSignInError));
$("create-passkey").addEventListener("click", () => createPasskey().catch(onCreatePasskeyError));
$("unlock-passkey").addEventListener("click", () => signIn().catch(onSignInError));
mountPhraseEntryOnce(); // 🤖 the one phrase field, parked in its door step until needed
$("apple-signin").addEventListener("click", startAppleSignIn);
$("google-signin").addEventListener("click", (e) => startOidcSignIn("google", e));
$("microsoft-signin").addEventListener("click", (e) => startOidcSignIn("microsoft", e));
$("github-signin").addEventListener("click", (e) => startOidcSignIn("github", e));
// The instant the Apple confirmation proceeds, this page navigates away —
// the waiting face covers whatever frames remain (bfcache return releases it).
window.addEventListener("pagehide", engageSiwaCover);
// Coming BACK from Apple (bfcache restore) must not strand a spinning button.
window.addEventListener("pageshow", (e) => {
  if (!e.persisted) return;
  releaseApplePending();
  // …nor a "Sign in somewhere else" that left for another server.
  $("join-elsewhere-go").disabled = false;
  $("join-elsewhere-status").textContent = "";
});
$("cookie-ask").addEventListener("click", () => $("cookie-dialog").showModal());
$("cookie-close").addEventListener("click", () => $("cookie-dialog").close());
$("cookie-dialog").addEventListener("click", (e) => {
  if (e.target === $("cookie-dialog")) $("cookie-dialog").close(); // backdrop tap
});
$("email-signin").addEventListener("click", openEmailDoor);
$("email-back").addEventListener("click", closeEmailDoor);
$("email-form").addEventListener("submit", sendEmailCode);
$("email-code-form").addEventListener("submit", verifyEmailCode);
// The all-ways step: each door invokes the SAME handler as the main card's
// version — the step is another surface, never another code path.
$("other-ways").addEventListener("click", openOtherWays);
$("otherways-back").addEventListener("click", closeOtherWays);
$("otherways-apple").addEventListener("click", startAppleSignIn);
$("otherways-google").addEventListener("click", (e) => startOidcSignIn("google", e));
$("otherways-microsoft").addEventListener("click", (e) => startOidcSignIn("microsoft", e));
$("otherways-github").addEventListener("click", (e) => startOidcSignIn("github", e));
$("combine-oidc-go").addEventListener("click", (e) => {
  if (combine && OIDC_WEB[combine.kind]) startOidcSignIn(combine.kind, e, { intent: "merge-" + combine.kind, select: true });
});
$("otherways-email").addEventListener("click", openEmailDoor);
$("otherways-passkey").addEventListener("click", () => signIn().catch(onSignInError));
// 🤖 Sign-in-first invites: the "…" menu, its two steps, and the key step.
$("join-more-btn").addEventListener("pointerdown", () => { setJoinMenuPointerOpen(true); });
$("join-more-btn").addEventListener("click", () => {
  if (joinMenuOpen()) closeJoinMenu(true); else openJoinMenu();
});
$("join-in-app").addEventListener("click", () => {
  if (consumeJoinReturn({ app: true })) return;
  setStatus(joinLapsedLine(), "error");
});
$("join-anon").addEventListener("click", () => { closeJoinMenu(false); openJoinStep("join-anon-step", "join-anon-title"); });
$("join-elsewhere").addEventListener("click", () => { closeJoinMenu(false); openJoinStep("join-elsewhere-step", "join-elsewhere-title"); });
$("join-anon-back").addEventListener("click", () => closeJoinStep("join-anon-step"));
$("join-anon-go").addEventListener("click", () => {
  $("join-anon-go").disabled = true;
  $("join-anon-back").disabled = true;
  if (consumeJoinReturn({ anon: true })) return;
  // The hour-long return lapsed while they read: say so, don't go dead.
  $("join-anon-go").disabled = false;
  $("join-anon-back").disabled = false;
  setStatus(joinLapsedLine(), "error");
});
// 🤖 The pending join is shared across this origin's tabs (localStorage);
// when another tab takes it, this one stands its join card down.
window.addEventListener("storage", (e) => {
  if (e.key !== JOIN_RETURN_KEY || !joinSeenHere || joinDeclined) return;
  if (e.newValue === null) {
    if (joinReturnStatus(e.oldValue || "", Date.now()).live) joinTakenElsewhere(); // a lapsed one just expired
    return;
  }
  // Another tab opened a different invite while this one is joining: ask
  // now, rather than at the moment sign-in finishes.
  const next = joinReturnStatus(e.newValue, Date.now()).live;
  if (next && joinSwitched(paintedJoinURL, next.url) && !state.token &&
      document.querySelector("main.card").classList.contains("joining")) showJoinSwitch(next);
});
$("join-switch-go").addEventListener("click", acceptJoinSwitch);
$("join-switch-no").addEventListener("click", declineJoinSwitch);
$("join-elsewhere-back").addEventListener("click", () => closeJoinStep("join-elsewhere-step"));
$("join-elsewhere-form").addEventListener("submit", goSignInElsewhere);
$("join-name-form").addEventListener("submit", (e) => {
  e.preventDefault();
  const name = cleanPersonName($("join-name-input").value);
  if (!name) {
    $("join-name-status").textContent = "Add the name people there should see.";
    $("join-name-input").focus();
    return;
  }
  setJoinProfile({ name, note: cleanNote($("join-note-input").value) });
  $("join-name-go").disabled = true;
  if (consumeJoinReturn({ anon: joinNameAnon })) return;
  // The hour-long return lapsed while they typed: say so, don't go dead.
  setJoinProfile(null);
  $("join-name-go").disabled = false;
  if (joinNameAnon) setStatus(joinLapsedLine(), "error");
  else joinLapsed();
});
$("join-key-skip").addEventListener("click", () => {
  $("join-key-go").disabled = true;
  $("join-key-skip").disabled = true;
  // No key — the space claims and Eleven offers the save later.
  if (!consumeJoinReturn()) joinLapsed();
});

// The SiwA web round trip lands back here as #siwa=<id_token>&state=web.<r>
// (siwa.go's trampoline — the fragment never reaches the server). The state
// must match the one this tab minted before leaving for Apple; the hash is
// cleared either way, so a reload can't replay the token.
let siwaBooting = false; // claims the boot — the cold-open path below stands down
{
  const m = location.hash.match(/^#siwa=([^&]*)&state=([^&]*)$/);
  if (m) {
    siwaBooting = true;
    // The pre-paint gate already put the waiting face up (html.siwa-wait) —
    // the clean card never shows.
    history.replaceState(null, "", location.pathname + location.search);
    const minted = sessionStorage.getItem("home_siwa_state") || "";
    sessionStorage.removeItem("home_siwa_state");
    // The methods step's round-trip markers (add-Apple's stashed proof, the
    // confirm-with-Apple return flag, the serialized in-progress intent) —
    // consumed exactly once, here, so a reload can't replay any of them.
    const linkMark = sessionStorage.getItem("home_siwa_link");
    const methodsReturn = !!sessionStorage.getItem("home_methods_return");
    const methodsIntent = sessionStorage.getItem("home_methods_intent") || "";
    sessionStorage.removeItem("home_siwa_link");
    sessionStorage.removeItem("home_methods_return");
    sessionStorage.removeItem("home_methods_intent");
    if (minted && decodeURIComponent(m[2]) === minted) {
      if (linkMark) finishSiwaLink(decodeURIComponent(m[1]), linkMark);
      else if (methodsIntent === "merge-apple") finishSiwaMergeProve(decodeURIComponent(m[1]));
      else finishSiwa(decodeURIComponent(m[1]), methodsReturn, methodsIntent);
    } else {
      // A state that didn't start here: straight to the signed-out card.
      finishHomeLoader({ immediate: true });
      setStatus("That Apple sign-in didn’t start here — try again.", "error");
    }
  }
}

// The OIDC web round trips (Google today) land as #oidc=<id_token>&state=
// (oidc.go's provider-blind trampoline). Which door was opened — and the
// nonce the verifier must see round-trip — rides home_oidc_state, minted
// beside the state before departure. Same one-shot marker consumption as
// the #siwa= leg above.
let oidcBooting = false; // claims the boot — the cold-open path below stands down
if (!siwaBooting) {
  const m = location.hash.match(/^#oidc=([^&]*)&state=([^&]*)$/);
  if (m) {
    oidcBooting = true;
    history.replaceState(null, "", location.pathname + location.search);
    let rec = null;
    try { rec = JSON.parse(sessionStorage.getItem("home_oidc_state") || "null"); } catch { /* mangled */ }
    sessionStorage.removeItem("home_oidc_state");
    const linkMark = sessionStorage.getItem("home_siwa_link");
    const methodsReturn = !!sessionStorage.getItem("home_methods_return");
    const methodsIntent = sessionStorage.getItem("home_methods_intent") || "";
    sessionStorage.removeItem("home_siwa_link");
    sessionStorage.removeItem("home_methods_return");
    sessionStorage.removeItem("home_methods_intent");
    if (rec && rec.state && OIDC_WEB[rec.provider] && decodeURIComponent(m[2]) === rec.state) {
      if (linkMark) finishOidcLink(rec, decodeURIComponent(m[1]), linkMark);
      else if (methodsIntent === "merge-" + rec.provider) finishOidcMergeProve(rec, decodeURIComponent(m[1]));
      else finishOidc(rec, decodeURIComponent(m[1]), methodsReturn, methodsIntent);
    } else {
      finishHomeLoader({ immediate: true });
      setStatus("That sign-in didn’t start here — try again.", "error");
    }
  }
}

// The code-flow return leg (GitHub) lands as #oauth=<code>&state=web.<r>
// (github.go's GET trampoline). Same one-shot consumption; the code is
// single-use and worthless without the server-held secret either way.
let oauthBooting = false; // claims the boot — the cold-open path below stands down
if (!siwaBooting && !oidcBooting) {
  const m = location.hash.match(/^#oauth=([^&]*)&state=([^&]*)$/);
  if (m) {
    oauthBooting = true;
    history.replaceState(null, "", location.pathname + location.search);
    let rec = null;
    try { rec = JSON.parse(sessionStorage.getItem("home_oidc_state") || "null"); } catch { /* mangled */ }
    sessionStorage.removeItem("home_oidc_state");
    const linkMark = sessionStorage.getItem("home_siwa_link");
    const methodsReturn = !!sessionStorage.getItem("home_methods_return");
    const methodsIntent = sessionStorage.getItem("home_methods_intent") || "";
    sessionStorage.removeItem("home_siwa_link");
    sessionStorage.removeItem("home_methods_return");
    sessionStorage.removeItem("home_methods_intent");
    if (rec && rec.state && OIDC_WEB[rec.provider] && decodeURIComponent(m[2]) === rec.state) {
      if (linkMark) finishOidcLink(rec, decodeURIComponent(m[1]), linkMark);
      else if (methodsIntent === "merge-" + rec.provider) finishOidcMergeProve(rec, decodeURIComponent(m[1]));
      else finishOidc(rec, decodeURIComponent(m[1]), methodsReturn, methodsIntent);
    } else {
      finishHomeLoader({ immediate: true });
      setStatus("That sign-in didn’t start here — try again.", "error");
    }
  }
}

// The mail's magic link (email.go) lands here as #email=<address>&code=<6
// digits> — the same values the mail asks you to type, riding the fragment,
// which never reaches any server. It runs the ordinary /api/email/verify, so
// the code's single-use/expiry/attempt machinery is the whole story — and it
// works in any browser, recovery-grade, exactly like typing the code. The
// hash clears before the verify, so a reload can't rerun the (single-use
// anyway) code.
let emailLinkBooting = false; // claims the boot — the cold-open path below stands down
if (!siwaBooting && !oidcBooting && !oauthBooting && location.hash.indexOf("#email=") === 0) {
  emailLinkBooting = true;
  // The pre-paint gate already put the waiting face up (html.siwa-wait) —
  // the clean card never shows.
  const m = location.hash.match(/^#email=([^&]*)&code=(\d{6})$/);
  history.replaceState(null, "", location.pathname + location.search);
  if (m) {
    finishEmailLink(decodeURIComponent(m[1]), m[2]);
  } else {
    // A mangled link (a mail client truncated it): lift to the doors.
    finishHomeLoader({ immediate: true });
    setStatus("That sign-in link didn’t work — request a fresh code.", "error");
  }
}

$("account-menu-btn").addEventListener("pointerdown", () => { kebabPointerOpen = true; });
$("account-menu-btn").addEventListener("click", () => {
  if (accountMenuOpen()) closeAccountMenu(true); else openAccountMenu();
});
// Sign out is technically instant (local state clears) — the ~700ms beat
// makes it read as the event it is (Paul's rule: meaningful transitions
// earn a working state; case-by-case, not universal).
function signOutWithBeat() {
  $("signout-guard").classList.add("hidden");
  const card = document.querySelector("main.card");
  card.classList.add("waiting");
  setTimeout(() => {
    card.classList.remove("waiting");
    signOut();
  }, 700);
}
// 🤖 Signing out deletes this browser's key. When it is the ONLY thing that
// opens the saved list, that would lock it for good — startSignOut asks
// first, inline (never a browser confirm()).
$("signout").addEventListener("click", startSignOut);
$("signout-guard-go").addEventListener("click", signOutWithBeat);
$("signout-guard-add").addEventListener("click", startAddUnlock);
$("signout-guard-cancel").addEventListener("click", () => {
  $("signout-guard").classList.add("hidden");
  paintUnlockNudge();
  $("account-menu-btn").focus();
});
$("open-devices").addEventListener("click", () => { closeAccountMenu(false); openDevices(); });
$("approve-start").addEventListener("click", () => startApproval().catch(() => ndSet({ type: "failed" })));
// From the join's key step: the sealed view's approve flow, in place of the
// step; an approval lands in showVault → back to the space.
$("join-key-approve").addEventListener("click", () => {
  showSealedVault({ forApproval: true });
  startApproval().catch(() => ndSet({ type: "failed" }));
});
$("approve-new-match").addEventListener("click", () => {
  ndSet({ type: "confirmed" });
  if (nd.phase === "comparing") $("approve-new-cancel").focus();
});
$("approve-new-cancel").addEventListener("click", cancelNewDevice);
$("approve-card-go").addEventListener("click", () => {
  if (ap.phase === "idle") reviewApproval().catch(() => apSet({ type: "failed" }));
  else if (ap.phase === "comparing") approveNow();
});
$("approve-card-no").addEventListener("click", approverSecondary);
// The approver's inbox only runs while the list is on screen in a visible
// tab; coming back to the tab looks again straight away.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && canApprove() && ap.phase === "idle") scheduleInbox(0);
});
$("devices-back").addEventListener("click", closeDevices);
$("devices-push-on").addEventListener("click", turnOnPush);
$("devices-push-off").addEventListener("click", turnOffPush);
// 🤖 An approval notification tapped while this page is already open: the
// service worker focuses it and says so — look at the inbox now.
if ("serviceWorker" in navigator) {
  navigator.serviceWorker.addEventListener("message", (e) => {
    if (e.data && e.data.type === "eleven-approval" && canApprove() && ap.phase === "idle") scheduleInbox(0);
  });
}
// …and opened from one: #approve has done its job once the list (which
// checks the inbox as it appears) is up — drop it from the address.
if (location.hash === "#approve") history.replaceState(null, "", location.pathname + location.search);
$("devices-add").addEventListener("click", startAddUnlock);
// 🤖 Phrase sign-in's wiring (the phrase section above).
$("unlock-nudge-make").addEventListener("click", () => startPhrase("make", "vault"));
$("phrase-covered-go").addEventListener("click", () => { $("phrase-covered").classList.add("hidden"); openDevices(); });
$("phrase-covered-ok").addEventListener("click", () => { $("phrase-covered").classList.add("hidden"); $("account-menu-btn").focus(); });
$("wu-phrase-go").addEventListener("click", () =>
  startPhrase(accountHasPhrase() ? "replace" : "add", "devices"));
$("otherways-phrase").addEventListener("click", openPhraseStep);
$("phrase-back").addEventListener("click", closePhraseStep);
$("sealed-phrase").addEventListener("click", openSealedPhrase);
$("sealed-phrase-cancel").addEventListener("click", closeSealedPhrase);
$("methods-confirm-phrase").addEventListener("click", openConfirmPhrase);
$("phrase-make-back").addEventListener("click", () => closePhraseMake(false));
$("noprf-make").addEventListener("click", () => {
  const from = passkeyFlavour === "unlock" ? "devices" : "methods";
  setPasskeyFlavour("signin");
  startPhrase("make", from);
});
$("noprf-later").addEventListener("click", leavePasskeyStep);
$("unlock-nudge-later").addEventListener("click", () => {
  try { localStorage.setItem("home_unlock_nudge_until", String(Date.now() + NUDGE_SNOOZE_MS)); } catch { /* shows again next time */ }
  $("unlock-nudge").classList.add("hidden");
  $("account-menu-btn").focus(); // the nudge's own buttons just vanished
});
// Sign-in options (issue #1098): the kebab's serial step family. The list's
// own controls (row kebabs, first-add buttons) are wired per render.
$("how-signin").addEventListener("click", () => { closeAccountMenu(false); openMethods(); });
$("methods-back").addEventListener("click", closeMethods);
$("methods-confirm-back").addEventListener("click", () => {
  const from = pendingIntent && /-phrase$/.test(pendingIntent.kind) ? (pendingIntent.from || "devices") : "";
  setPendingIntent(null); // backing out cancels the parked change
  // 🤖 A phrase change came from Ways to unlock or the spaces list — back there.
  if (from === "devices" || from === "vault") {
    for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden");
    if (from === "devices") openDevices(); else showVault();
    return;
  }
  backToMethodsList("", "", { reload: false });
});
$("methods-confirm-passkey").addEventListener("click", confirmMethodsPasskey);
$("methods-confirm-apple").addEventListener("click", confirmMethodsApple);
$("methods-confirm-google").addEventListener("click", (e) => confirmMethodsOidc("google", e));
$("methods-confirm-microsoft").addEventListener("click", (e) => confirmMethodsOidc("microsoft", e));
$("methods-confirm-github").addEventListener("click", (e) => confirmMethodsOidc("github", e));
$("methods-confirm-email").addEventListener("click", confirmMethodsEmail);
$("methods-cemail-form").addEventListener("submit", cemailSend);
$("methods-cemail-code-form").addEventListener("submit", cemailVerify);
$("methods-email-back").addEventListener("click", () => backToMethodsList("", "", { reload: false }));
$("methods-email-form").addEventListener("submit", methodsEmailSend);
$("methods-email-code-form").addEventListener("submit", methodsEmailVerify);
$("methods-passkey-back").addEventListener("click", leavePasskeyStep);
$("methods-passkey-create").addEventListener("click", addPasskeyCeremony);
// The combine step (#1098's merge): offer → prove → its spaces → the merge.
$("combine-offer-go").addEventListener("click", openCombineStep);
$("combine-back").addEventListener("click", () => {
  setCombine(null); // cancel leaves both accounts untouched
  backToMethodsList("", "", { reload: false });
});
$("combine-code-form").addEventListener("submit", combineCodeVerify);
$("combine-resend").addEventListener("click", combineRequestCode);
$("combine-apple-go").addEventListener("click", combineAppleProve);
$("combine-unlock").addEventListener("click", combineUnlock);
$("combine-skip").addEventListener("click", combineSkip);
$("combine-skip-yes").addEventListener("click", combineSkipYes);
$("combine-skip-no").addEventListener("click", combineVaultStage);
$("open-create").addEventListener("click", openCreate);
// Back from the slider: the list (it's the only step there is).
$("create-back").addEventListener("click", closeCreate);
$("create-done").addEventListener("click", closeCreate);
// (Creating a space is the fader now — mounted in openCreate; see fader.js.)
$("upgrade-back").addEventListener("click", closeUpgrade);
$("claim-back").addEventListener("click", closeClaim);
// Live fuzzy filter: re-render the (unlocked) list on each keystroke. The input
// lives outside #spaces, so re-rendering the lists never steals its focus.
$("space-search").addEventListener("input", () => { if (vault) showVault(); });

// Learn whether this home server offers self-serve space creation, and reveal
// the + on the list if it does (and we're already signed in — session rehydrate).
apiJSON("/api/features")
  .then((f) => {
    setSpacesEnabled(!!f.spaces);
    // The no-account demo path — newcomers only: a browser that has ever
    // signed in (the #1112 marker) has outgrown the demo card.
    // …and never on an invite's sign-in card: they're joining a real space.
    $("demo-offer").classList.toggle("hidden", !f.demo || everSignedIn() || !!joinReturnURL());
    if (vault) $("open-create").classList.toggle("hidden", !canCreateSpace());
    // If the list rendered before this answer, re-render: the lazy ledger read
    // (Upgrade affordance) only triggers once spacesEnabled is known.
    if (vault && !$("vault").classList.contains("hidden")) showVault();
  })
  .catch(() => { /* older home server without the endpoint: leave the + hidden */ });

// The ambient smoke + motes background (bootscene.js) drifts behind every state
// of the page, for everyone — started once, left running.
startHomeLoader();

// The composing veil (raised pre-paint by the inline gate) lifts only now —
// composeCard() has run, so the card's first visible frame is its final
// composition. compose-reveal keeps the lift near-instant.
document.documentElement.classList.add("compose-reveal");
document.documentElement.classList.remove("composing");
requestAnimationFrame(() => requestAnimationFrame(() =>
  document.documentElement.classList.remove("compose-reveal")));

// 🤖 Another page on this origin (a space's save, a restore) heard that this
// browser was removed from "Your devices" and signed it out — say so once,
// on the doors.
try {
  if (localStorage.getItem(REMOVED_NOTE_KEY) && !state.token && !persistedSession()) {
    localStorage.removeItem(REMOVED_NOTE_KEY);
    setStatus(REMOVED_COPY, "");
  }
} catch { /* no storage — nothing was noted */ }

// Rehydrate a same-tab session (e.g. a reload): the DEK and token are still in
// sessionStorage, so the vault can reopen without a ceremony. The loading chrome
// (the Eleven lockup + tagline, already up pre-paint via html.booting) hides the
// Sign-in flash until the list has decrypted; finishHomeLoader lifts it — fading
// the content in over the smoke — whether we land on the vault or, if the session
// went stale, back on Sign-in.
if (state.token && state.dek) {
  (async () => {
    try {
      const got = await fetchBlob(state.token);
      if (got) {
        setDekKey(await importDEK(state.dek));
        const opened = await openBlob(got.bytes, dekKey);
        setVault({ obj: opened.obj, keys: opened.keys, version: got.version });
        setStatus("");
        showVault();
        // 🤖 A session from before device keys (or one whose wrap was
        // removed) gets this browser's wrap back, quietly.
        ensureDeviceWrap().then(showVaultIfVisible).catch(() => {});
      } else {
        // A fresh, still-unsaved vault reloaded: the tab kept its DEK and
        // the pending wraps (stashPendingKeys) — pick up where it was.
        setDekKey(await importDEK(state.dek));
        let keys = {};
        keys = pendingKeysFor(sessionStorage, state.dek) || {};
        setVault({ obj: { v: 1, servers: [] }, keys, version: "0" });
        setDevice(device || await loadDevice());
        setStatus("");
        showVault();
        ensureDeviceWrap().catch(() => {});
      }
    } catch { /* token or DEK went stale; the button still works */ }
    finally { finishHomeLoader(); }
  })();
} else if (!siwaBooting && !oidcBooting && !oauthBooting && !emailLinkBooting) {
  // The cold open (stay signed in, Option A): no tab session, but a live
  // persisted token in localStorage. Adopt it and land exactly like an anchor
  // sign-in — the sealed prompt when a blob exists, the empty list when not;
  // the DEK was never persisted, so the passkey ceremony stays the only way
  // to plaintext. Acceptance rolls the 30-day expiry; a REJECTED token
  // (revoked server-side) clears the persisted session and falls to the
  // doors — a flaky network doesn't, it just gets this boot no further.
  // Every path lifts the pre-paint cover.
  const saved = persistedSession();
  if (saved) {
    (async () => {
      try {
        await enterAnchorSession({ token: saved.token, created: false });
        persistSession(saved.token, saved.method); // accepted — another 30 days
      } catch (e) {
        if (/\b401\b/.test((e && e.message) || "")) clearPersistedSession();
      } finally { finishHomeLoader(); }
    })();
  } else if (document.documentElement.classList.contains("booting")) {
    // The gate raised the cover for a session that didn't survive the read
    // (expired between frames, or unparseable) — tidy up and lift to the doors.
    clearPersistedSession();
    finishHomeLoader();
  }
}
