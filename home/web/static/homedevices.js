// 🤖 homedevices.js: your devices and approve-from-a-device on the home page,
// split out of home.js (docs/home-modules.md, slice 6). Your devices is the
// management surface of rung 1 (devicekey.js): the browsers that keep a key,
// removing one, the approval-push toggle, and the sole-unlock guards (the
// sign-out guard and the unlock nudge). Approve from a device is rung 3
// (approvals.js): both halves, the new browser asking and the unlocked one
// approving, over the opaque relay.
//
// Eager: showVault checks the approver inbox on every list render.
// Shared state comes from homestate.js; the home.js behaviours it calls back
// into come through homeverbs.js.
import { openBlob, sealBlob } from "/static/crypto.js";
import {
  DEVICE_PREFIX, deviceEntryOf, deviceLabel, deviceRevokeKey, keyEntryKind, listUnlockDevices,
  hasWayInBeyondDevices, unlockCount, withRemovedDevice,
} from "/static/devicekey.js";
import {
  allowCounts, approverStep, approverView, commitFor, formatSAS, newApprovalKeys, newDeviceStep, openHandover, openLabel,
  pickNewer, pickWaiting, requesterCopy, sasFor, sealLabel, spokenSAS, wrapForNewDevice,
} from "/static/approvals.js";
import { checkRemoved, fetchBlob, isRemovedResponse, putBlob } from "/static/backup-core.js";
import { currentPushState, disableApprovalPush, enableApprovalPush } from "/static/homepush.js";
import { PHRASE_ENTRY } from "/static/phrase.js";
import { dekKey, device, livePasskeys, setPasskeyFlavour, setVault, state, vault } from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import {
  devicesFlash, loadPmAnchors, openSealedPhrase, paintSealedOptions, passkeyTried, pmStatus, renderPhraseGroup, renderPmGroup, sealedInfo,
  setArmedPhraseRemove,
} from "/static/homephrase.js";
import { emptyLine } from "/static/homespaces.js";
import { LINK_WORDS, lockedScreen, MAIN_WORDS } from "/static/lockedscreen.js";

const $ = (id) => document.getElementById(id);

// ---- your devices (🤖 rung 1's management surface) -------------------------------

// The browsers whose own wrap is in the vault — the keys map is the source of
// truth, obj.devices only names them (devicekey.js listUnlockDevices).
// Removing one drops its wrap: it can't open the saved list on its next
// cold open. 🤖 And it sticks: a tombstone in the vault stops it adding
// itself back, and home signs it out (its sessions are revoked), so it
// needs approving again (removeDevice). Honest limit, stated in
// docs/accounts-and-recovery.md: a removed device that kept a copy of the
// DEK is not cryptographically revoked until the DEK rotates (a follow-up —
// passkey wraps need a ceremony to re-wrap).
let armedDevice = "";

export function devicesStatus(msg, kind) {
  const el = $("devices-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

export function openDevices() {
  verbs.hideVault();
  armedDevice = "";
  setArmedPhraseRemove(false);
  devicesStatus("");
  devicesFlash("");
  pmStatus("");
  loadPmAnchors(); // 🤖 the password-manager group fills in as it arrives
  $("devices").classList.remove("hidden");
  renderDevices();
  $("devices-title").focus();
}

export function closeDevices() {
  armedDevice = "";
  $("devices").classList.add("hidden");
  if (vault) verbs.showVault(); else verbs.showSealedVault();
}

// startAddUnlock is every "Add another way to unlock" button: today that's
// a new passkey (in a password manager or on a security key), through the
// Sign-in options step family — which confirms it's you first when needed.
export function startAddUnlock() {
  verbs.hideVault();
  $("devices").classList.add("hidden");
  $("unlock-nudge").classList.add("hidden");
  $("signout-guard").classList.add("hidden");
  setPasskeyFlavour("unlock"); // 🤖 E's words, and Back returns to Ways to unlock
  verbs.startAddPasskey();
}

export function renderDevices() {
  const box = $("devices-list");
  box.textContent = "";
  const rows = vault ? listUnlockDevices(vault.obj, vault.keys, device ? device.id : "") : [];
  if (!rows.length) {
    box.append(emptyLine("No browsers keep a key to your spaces yet."));
  } else {
    const ul = document.createElement("ul");
    ul.className = "methods";
    for (const d of rows) ul.append(deviceRow(d));
    box.append(ul);
  }
  // 🤖 Keys in a password manager and the phrase list in their own groups;
  // "others" is what's left — entries a newer build wrote.
  const others = Object.keys((vault && vault.keys) || {})
    .filter((k) => keyEntryKind(k) === "unknown" && k !== PHRASE_ENTRY).length;
  renderPmGroup();
  renderPhraseGroup();
  $("devices-note").textContent = others > 0
    ? (others === 1 ? "1 other way to unlock is set up, too." : others.toLocaleString() + " other ways to unlock are set up, too.")
    : "";
  $("devices-add").classList.toggle("hidden", !window.PublicKeyCredential || !(vault && dekKey));
  paintPushRow();
}

// 🤖 Approval pushes on this browser (homepush.js): "Turn on notifications"
// so a new device asking to open your spaces pings here, rather than
// waiting for this page to be open. Only an unlocked browser offers it —
// only it can approve.
const PUSH_COPY = {
  off: "Get a notification on this browser when a new device asks to open your spaces.",
  on: "This browser gets a notification when a new device asks to open your spaces.",
  blocked: "Notifications are blocked for this site in your browser’s settings.",
};
async function paintPushRow() {
  const box = $("devices-push");
  const st = vault && dekKey && vault.version !== "0" ? await currentPushState() : "unsupported";
  box.classList.toggle("hidden", st === "unsupported");
  if (st === "unsupported") return;
  $("devices-push-note").textContent = PUSH_COPY[st];
  $("devices-push-on").classList.toggle("hidden", st !== "off");
  $("devices-push-off").classList.toggle("hidden", st !== "on");
}
export async function turnOnPush() {
  const btn = $("devices-push-on");
  btn.disabled = true;
  devicesStatus("");
  try {
    const ok = await enableApprovalPush(state.token);
    if (!ok) devicesStatus("Notifications weren’t turned on — your browser may have said no.", "error");
  } catch {
    devicesStatus("Couldn’t turn on notifications — try again.", "error");
  } finally {
    btn.disabled = false;
  }
  await paintPushRow();
  ($("devices-push-off").classList.contains("hidden") ? $("devices-push-on") : $("devices-push-off")).focus();
}
// 🤖 The same offer, once, in the list (mockup 08): a browser that can open
// the spaces is the one a locked-out device needs to reach. One card at a
// time, so the "make a phrase" nudge goes first; "Not now" snoozes it.
export async function paintPushCard() {
  const due = () => !!(vault && dekKey && vault.version !== "0" && (vault.obj.servers || []).length) &&
    $("unlock-nudge").classList.contains("hidden") && !snoozed("home_push_card_until");
  const show = due() && await currentPushState() === "off" && due();
  $("push-card").classList.toggle("hidden", !show);
}
async function turnOnPushFromCard() {
  $("push-card-on").disabled = true;
  const ok = await enableApprovalPush(state.token).catch(() => false);
  $("push-card-on").disabled = false;
  verbs.vaultStatus(ok ? PUSH_COPY.on : "Notifications weren’t turned on — your browser may have said no.", ok ? "ok" : "error");
  await paintPushCard();
  if ($("push-card").classList.contains("hidden")) $("account-menu-btn").focus();
}
export async function turnOffPush() {
  await disableApprovalPush(state.token).catch(() => {});
  await paintPushRow();
  if (!$("devices-push-on").classList.contains("hidden")) $("devices-push-on").focus();
}

function deviceRow(d) {
  const li = document.createElement("li");
  li.dataset.key = d.id;
  const main = document.createElement("div");
  main.className = "method-main";
  const name = document.createElement("span");
  name.className = "method-name";
  name.textContent = d.label;
  const sub = document.createElement("span");
  sub.className = "method-added";
  sub.textContent = d.current ? "This browser" : (d.added ? verbs.methodAdded(Math.floor(d.added / 1000)) : "");
  main.append(name);
  if (sub.textContent) main.append(sub);
  li.append(main);
  if (d.current) {
    // 🤖 Removing THIS browser is signing out (with sign-out's own guard
    // when it's the only way in) — offered here so the row isn't a dead end.
    const out = document.createElement("button");
    out.type = "button";
    out.className = "pill";
    out.textContent = "Sign out";
    out.setAttribute("aria-label", "Sign out of this browser");
    out.addEventListener("click", startSignOut);
    li.append(out);
    return li;
  }
  const longName = d.label + (sub.textContent ? ", " + sub.textContent : "");
  if (armedDevice === d.id) {
    li.classList.add("armed");
    // 🤖 Say what Remove does before it happens: it signs that device out
    // for good (until it's approved again) — and, honestly, what it doesn't.
    const why = document.createElement("p");
    why.className = "row-confirm";
    why.id = "device-confirm-" + d.id;
    why.textContent = "Remove " + d.label + "? It will be signed out of Eleven and need approving again to open your spaces. Spaces already open on it stay until they’re signed out there.";
    const yes = document.createElement("button");
    yes.type = "button";
    yes.className = "pill danger-ink";
    yes.textContent = "Remove";
    yes.setAttribute("aria-label", "Yes, remove " + longName);
    yes.setAttribute("aria-describedby", why.id);
    yes.addEventListener("click", () => removeDevice(d));
    const no = document.createElement("button");
    no.type = "button";
    no.className = "pill";
    no.textContent = "Keep";
    no.setAttribute("aria-label", "Keep " + longName);
    no.addEventListener("click", () => { armedDevice = ""; renderDevices(); focusDeviceRow(d.id); });
    li.append(yes, no, why);
  } else {
    const rm = document.createElement("button");
    rm.type = "button";
    rm.className = "pill";
    rm.textContent = "Remove";
    rm.setAttribute("aria-label", "Remove " + longName);
    rm.addEventListener("click", () => { armedDevice = d.id; renderDevices(); focusDeviceRow(d.id); });
    li.append(rm);
  }
  return li;
}

function focusDeviceRow(id) {
  const li = $("devices-list").querySelector('li[data-key="' + id + '"]');
  const btn = li && li.querySelector("button");
  if (btn) btn.focus(); else $("devices-title").focus();
}

async function removeDevice(d) {
  armedDevice = "";
  if (unlockCount(vault && vault.keys, livePasskeys) < 2) {
    // removeDeviceFromVault would refuse anyway: nothing may remove the last way in.
    renderDevices();
    devicesStatus("That’s the only thing that can open your spaces — add another way to unlock before removing it.", "error");
    return;
  }
  if (!dekKey) {
    renderDevices();
    devicesStatus("Open your spaces on this browser first, then try again.", "error");
    return;
  }
  devicesStatus("Removing…", "busy");
  try {
    // 🤖 Sign it out first (home/devicesessions.go): if that fails nothing
    // has changed and Remove can simply be tried again. Then the vault
    // edit: its wrap goes and a tombstone stays, so it can't quietly add
    // itself back.
    const r = await fetch("/api/device-session/revoke", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ key: await deviceRevokeKey(dekKey, d.id) }),
    });
    checkRemoved(r);
    if (!r.ok) throw new Error("Couldn’t remove that device — try again.");
    const gone = await removeDeviceFromVault(d.id);
    renderDevices();
    devicesStatus(gone
      ? d.label + " is removed. It needs approving again to open your spaces."
      : "That device was already gone.", "ok");
  } catch (e) {
    if (e && e.removed) return; // THIS browser was removed meanwhile — already signed out
    renderDevices();
    devicesStatus(e.message || "Couldn’t remove that device — try again.", "error");
  }
  $("devices-title").focus();
}

// 🤖 removeDeviceFromVault: the removal edit on the stored vault — the
// device's wrap and label go, a tombstone stays (devicekey.js
// withRemovedDevice) — re-read and re-applied on a save race, so another
// device's save can neither undo it nor be lost to it. Never removes the
// last way in. True when something was removed.
async function removeDeviceFromVault(id) {
  for (let attempt = 0; attempt < 3; attempt++) {
    const got = await fetchBlob(state.token);
    if (!got) return false;
    const opened = await openBlob(got.bytes, dekKey);
    const had = !!opened.keys[DEVICE_PREFIX + id];
    if (had && unlockCount(opened.keys, livePasskeys) < 2) {
      throw new Error("That’s the only thing that can open your spaces — add another way to unlock before removing it.");
    }
    const next = withRemovedDevice({ obj: opened.obj, keys: opened.keys }, id, Date.now());
    const sealed = await sealBlob(next.obj, dekKey, next.keys);
    const v = await putBlob(state.token, sealed, got.version);
    if (v !== null) {
      setVault({ obj: next.obj, keys: next.keys, version: v });
      return had;
    }
  }
  throw new Error("Couldn’t remove that device — try again.");
}

// startSignOut is the account menu's Sign out (and "This browser"'s row in
// Your devices). Signing out deletes this browser's key, so when only device
// keys open the saved list it asks first, inline. 🤖 That used to fire only
// when this browser was the ONE key, but another device's key may already
// be dead (Safari's 7-day storage purge, a wiped phone) without the list
// knowing, so "two devices" was no promise of a way back (David, 2026-12).
export function startSignOut() {
  verbs.closeAccountMenu(false);
  if (onlyDevicesUnlock()) {
    if (!$("devices").classList.contains("hidden")) closeDevices();
    $("unlock-nudge").classList.add("hidden");
    $("signout-guard-text").textContent = soleUnlockIsThisBrowser()
      ? "This browser is the only thing that can open your saved spaces. If you sign out now, they can’t be opened again."
      : "Only your devices can open your saved spaces, and a device can lose its key without warning. Add another way to unlock before you sign out.";
    $("signout-guard").classList.remove("hidden");
    $("signout-guard-add").classList.toggle("hidden", !window.PublicKeyCredential);
    $("signout-guard-phrase").focus();
    return;
  }
  verbs.signOutWithBeat();
}

// The nudge shows while only device keys open the saved list (this
// browser's among them; see onlyDevicesUnlock). 🤖 It leads with "Make a phrase" (H); "Not now" snoozes it for
// 30 days on this browser (decision 5).
export const NUDGE_SNOOZE_MS = 30 * 24 * 60 * 60 * 1000;
function snoozed(key) {
  try { return Number(localStorage.getItem(key) || "0") > Date.now(); } catch { return false; }
}
function snooze(key) {
  try { localStorage.setItem(key, String(Date.now() + NUDGE_SNOOZE_MS)); } catch { /* shows again next time */ }
}
function soleUnlockIsThisBrowser() {
  return onlyDevicesUnlock() && unlockCount(vault.keys, livePasskeys) === 1;
}
// 🤖 This browser holds a key, and nothing but device keys (no phrase, no
// passkey) opens the list: hasWayInBeyondDevices says why that's fragile.
function onlyDevicesUnlock() {
  return !!(vault && dekKey && vault.version !== "0" && device &&
    deviceEntryOf(vault.keys, device) && !hasWayInBeyondDevices(vault.keys, livePasskeys));
}
export function paintUnlockNudge() {
  const show = onlyDevicesUnlock() && !snoozed("home_unlock_nudge_until");
  if (show) {
    $("unlock-nudge-text").textContent = soleUnlockIsThisBrowser()
      ? "Only this browser can open your saved spaces. Make a phrase, so losing it never locks you out."
      : "Only your devices can open your saved spaces. Make a phrase, so losing them never locks you out.";
  }
  $("unlock-nudge").classList.toggle("hidden", !show);
  paintPushCard();
}

// ---- approve from a device you already use (🤖 rung 3 — approvals.js) ------------
//
// Two halves on one page. A SEALED browser (signed in, no key) asks: it opens
// a request, shows the code, and adopts the DEK only once the person taps
// "They match" AND the other device allowed it. An UNLOCKED browser notices
// the request (a poll while the list is on screen; 🤖 an approval push from
// home — homepush.js — only makes it look sooner), steps the list aside for
// the approval screen (flow 7: a screen of its own, never a card in the
// list), pins the request's commitment BEFORE contributing, shows the code,
// and on "Allow" wraps the DEK to the new browser's key. The relay
// (home/approvals.go) only ever carries opaque values; the threat analysis
// is in approvals.js and docs/accounts-and-recovery.md.

// approvalAPI: the relay calls, keeping the status (404 = gone/expired).
async function approvalAPI(path, method = "GET", body) {
  const headers = { Authorization: "Bearer " + state.token };
  if (body) headers["Content-Type"] = "application/json";
  try {
    const r = await fetch(path, { method, headers, body: body ? JSON.stringify(body) : undefined });
    if (isRemovedResponse(r)) {
      // 🤖 This browser was removed elsewhere — the inbox poll is often
      // the first call to hear it.
      verbs.deviceRemoved();
      return { ok: false, status: 401, body: {} };
    }
    let data = {};
    if (r.status !== 204) data = await r.json().catch(() => ({}));
    return { ok: r.ok, status: r.status, body: data };
  } catch {
    return { ok: false, status: 0, body: {} }; // offline blip — callers retry
  }
}

// The new browser's side.
export let nd = { phase: "idle" };
let ndKeys = null;
let ndTimer = 0;
let ndClaiming = false;
let ndHint = 0;    // 🤖 the after-a-minute hint's timer; -1 once it's due
const ND_HINT_MS = 60 * 1000;
let ndBusyNote = false; // the relay said "too many requests" — say wait, not "went wrong"
const ND_LIVE = new Set(["waiting", "comparing", "claiming"]);

// 🤖 The locked card (mockup 11): one message, one button, one link, all three
// decided by lockedscreen.js. A request to another device runs in the same
// places, and the phrase, once unfolded, has the card to itself.
let ndStopped = false; // the person said the codes didn't match
let lockedNow = lockedScreen({});

const LOCKED_ICONS = {
  passkey: '<svg class="pk-ico" viewBox="0 0 16 16" width="15" height="15" fill="currentColor" aria-hidden="true"><circle cx="6" cy="4.4" r="2.7"/><path d="M1.2 13.9a4.8 4.8 0 0 1 9.6 0z"/><path fill-rule="evenodd" d="M12.1 7.3a2.1 2.1 0 0 1 2.06 2.52l1.6 1.6-1.2 1.2-.7-.7-.65.65-.85-.85-.62.62a2.1 2.1 0 1 1 .36-4.94zm-.9 1.6a.8.8 0 1 0 0 1.6.8.8 0 0 0 0-1.6z"/></svg>',
  device: '<svg class="pk-ico" viewBox="0 0 24 24" width="17" height="17" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><rect x="2" y="4" width="15" height="11" rx="1.8"/><path d="M6 19h7"/><rect x="16" y="9" width="6" height="11" rx="1.5"/></svg>',
  phrase: '<svg class="pk-ico" viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"><rect x="1" y="4.5" width="4" height="7" rx="1.2" fill="none" stroke="currentColor" stroke-width="1.5"/><rect x="6" y="4.5" width="4" height="7" rx="1.2" fill="none" stroke="currentColor" stroke-width="1.5"/><rect x="11" y="4.5" width="4" height="7" rx="1.2" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>',
};

// lockedLead: the way on the card's button, so the sheet doesn't list it again.
export function lockedLead() { return lockedNow.main || "device"; }

export function paintNewDevice() {
  if ($("vault-sealed").classList.contains("hidden")) return; // the heading is the list's again
  const s = lockedNow = lockedScreen({
    ways: sealedInfo.ways, tried: passkeyTried(), failed: sealedInfo.failed, nd, hinted: ndHint < 0,
    words: requesterCopy(nd, { busy: ndBusyNote, stopped: ndStopped, home: location.host }),
  });
  const phraseOpen = !$("sealed-phrase-slot").classList.contains("hidden");
  $("vault-title").textContent = s.title;
  const line = phraseOpen ? "" : s.line;
  if ($("locked-line").textContent !== line) $("locked-line").textContent = line; // announced once
  $("locked-line").classList.toggle("hidden", !line);
  $("locked-spin").classList.toggle("hidden", phraseOpen || !s.waiting);
  $("locked-code").classList.toggle("hidden", !s.code);
  if (s.code) {
    $("locked-code").textContent = formatSAS(s.code);
    $("locked-code").setAttribute("aria-label", spokenSAS(s.code));
  }
  const go = $("locked-go");
  go.classList.toggle("hidden", phraseOpen || !s.main);
  if (s.main) {
    go.innerHTML = LOCKED_ICONS[s.main] || ""; // static, in this file
    go.append(MAIN_WORDS[s.main]);
  }
  $("locked-link").classList.toggle("hidden", phraseOpen || !s.link);
  $("locked-link").textContent = s.link ? LINK_WORDS[s.link] : "";
  $("locked-back").classList.toggle("hidden", !verbs.joinReturnURL());
}

// lockedGo: the one button.
function lockedGo() { unlockBy(lockedNow.main); }

// unlockBy: a way in, from the button or picked in the sheet. Any way but
// another device takes back a request that's open, and clears what the last
// one said.
export function unlockBy(way) {
  if (way === "codesMatch") {
    ndSet({ type: "confirmed" });
    if (nd.phase === "comparing") $("vault-title").focus(); // "Now tap Allow on your other device"
    return;
  }
  if (way === "device" || way === "askAgain") { startApproval().catch(() => ndSet({ type: "failed" })); return; }
  if (way === "retry") {
    paintSealedOptions().then(() => { if (lockedNow.main) $("locked-go").focus(); });
    return;
  }
  withdrawRequest();
  stopNewDevice();
  if (way === "phrase") { openSealedPhrase(); return; }
  paintNewDevice();
  verbs.signIn().then(() => {
    // 🤖 Still locked: that passkey couldn't open the list. The button now
    // offers another way, so that's where a keyboard or screen reader lands.
    if (!$("vault-sealed").classList.contains("hidden") && lockedNow.main) $("locked-go").focus();
  }).catch(verbs.onSignInError);
}

export function ndSet(ev) {
  nd = newDeviceStep(nd, ev);
  paintNewDevice();
  if (!ND_LIVE.has(nd.phase)) { clearTimeout(ndTimer); ndKeys = null; }
  // 🤖 The other device answered while "Other ways in" was up: the code is here.
  if (nd.phase === "comparing" && !$("no-device").classList.contains("hidden")) {
    $("no-device").classList.add("hidden");
    verbs.showSealedVault({ forApproval: true });
  }
  if (nd.phase === "claiming") claimApproval();
}

export async function startApproval() {
  stopNewDevice();
  nd = newDeviceStep({ phase: "idle" }, { type: "restart" });
  paintNewDevice();
  $("locked-go").disabled = true;
  try {
    ndKeys = await newApprovalKeys();
    const r = await approvalAPI("/api/approvals", "POST", { commit: await commitFor(ndKeys.pub, ndKeys.nonce) });
    ndBusyNote = r.status === 429;
    if (!r.ok) { ndSet({ type: "failed" }); return; }
    ndHint = setTimeout(() => { ndHint = -1; paintNewDevice(); }, ND_HINT_MS);
    ndSet({ type: "opened", id: r.body.id });
    $("vault-title").focus(); // "Open Eleven on your other device"
    ndTimer = setTimeout(tickNewDevice, 2000);
  } finally {
    $("locked-go").disabled = false;
  }
}

async function tickNewDevice() {
  if (!ND_LIVE.has(nd.phase) || nd.phase === "claiming") return;
  const r = await approvalAPI("/api/approvals/" + encodeURIComponent(nd.id));
  // Cancelled — or both taps landed and the claim took over — meanwhile.
  if (!ND_LIVE.has(nd.phase) || nd.phase === "claiming") return;
  if (r.status === 404) { ndSet({ type: "expired" }); return; }
  if (r.ok) {
    const v = r.body;
    if (v.state === "declined") { ndSet({ type: "declined" }); return; }
    if (nd.phase === "waiting" && v.pub_a && v.nonce_a) {
      // An approver joined: open our commitment (name sealed to ITS key)
      // and show the code the person will compare.
      const me = device ? device.label : deviceLabel(navigator.userAgent, { maxTouchPoints: navigator.maxTouchPoints || 0 });
      const rr = await approvalAPI("/api/approvals/" + encodeURIComponent(nd.id) + "/reveal", "POST",
        { pub: ndKeys.pub, nonce: ndKeys.nonce, label: await sealLabel(me, v.pub_a) });
      if (!rr.ok) { ndSet({ type: rr.status === 404 ? "expired" : "failed" }); return; }
      ndSet({ type: "contributed", pubA: v.pub_a, nonceA: v.nonce_a,
        code: await sasFor(ndKeys.pub, ndKeys.nonce, v.pub_a, v.nonce_a) });
      $("locked-code").focus(); // the code is what to look at, not "They match"
    }
    if (v.state === "approved") ndSet({ type: "approved" });
  }
  if (ND_LIVE.has(nd.phase) && nd.phase !== "claiming") ndTimer = setTimeout(tickNewDevice, 2000);
}

// claimApproval runs only from "claiming" — both taps are in (approvals.js
// newDeviceStep). The wrap must come from the pubA the code covered.
async function claimApproval() {
  if (ndClaiming) return;
  ndClaiming = true;
  clearTimeout(ndTimer);
  // This exchange's values, pinned: nothing that happens meanwhile may swap
  // the key the code covered.
  const { id, pubA } = nd;
  const keys = ndKeys;
  try {
    const r = await approvalAPI("/api/approvals/" + encodeURIComponent(id) + "/claim", "POST");
    if (!r.ok || !r.body.wrap) throw new Error("claim " + r.status);
    const dek = await openHandover(r.body.wrap, keys.priv, pubA);
    const got = await fetchBlob(state.token);
    if (!got) throw new Error("no saved list");
    const opened = await openBlob(got.bytes, dek);
    await verbs.adoptDEK(dek);
    setVault({ obj: opened.obj, keys: opened.keys, version: got.version });
    ndSet({ type: "claimed" });
    verbs.showVault();
    verbs.vaultStatus("Unlocked. This browser can open your spaces now.", "ok");
    verbs.ensureDeviceWrap({ explicit: true }).then(verbs.showVaultIfVisible).catch(() => {});
  } catch {
    ndSet({ type: "failed" });
  } finally {
    ndClaiming = false;
    ndKeys = null;
  }
}

// 🤖 "They don't match": withdraw the request (the other screen's Allow
// goes with it) and say nothing was shared.
function codesDontMatch() {
  if (nd.phase !== "comparing") return;
  approvalAPI("/api/approvals/" + encodeURIComponent(nd.id), "DELETE");
  ndStopped = true;
  ndSet({ type: "cancelled" });
  $("locked-go").focus();
}

// 🤖 withdrawRequest takes a live request back (another way in, the join's
// Back, and Start fresh).
export function withdrawRequest() {
  if (nd.id && ND_LIVE.has(nd.phase)) approvalAPI("/api/approvals/" + encodeURIComponent(nd.id), "DELETE");
  if (nd.phase !== "idle") ndSet({ type: "cancelled" });
}

// backToJoin: this unlock came from a join's key step, where "Not now" is.
function backToJoin() {
  withdrawRequest();
  verbs.ensureVaultKeyForJoin("unlock");
}

function stopNewDevice() {
  clearTimeout(ndTimer);
  clearTimeout(ndHint);
  ndHint = 0;
  nd = { phase: "idle" };
  ndKeys = null;
  ndStopped = false;
}

// The approving side.
export let ap = { phase: "idle" };
let apKeys = null;
let apShownAt = 0; // 🤖 when the code on screen appeared (allowCounts)
let apPending = null; // the waiting request on offer: { id, commit }
let apTimer = 0;
let apInboxTimer = 0;
let apCloseTimer = 0;
const AP_POLL_MS = 2000;
const AP_INBOX_MS = 15000;

// canApprove: an unlocked, SAVED list on screen in a visible tab.
export function canApprove() {
  return !!(vault && dekKey && vault.version !== "0" && state.token &&
    !$("vault").classList.contains("hidden") && document.visibilityState === "visible");
}

export function scheduleInbox(ms = AP_INBOX_MS) {
  clearTimeout(apInboxTimer);
  apInboxTimer = setTimeout(checkInbox, ms);
}

async function checkInbox() {
  clearTimeout(apInboxTimer);
  if (!canApprove()) return; // resumes on the next showVault / visibilitychange
  if (ap.phase === "idle") {
    const r = await approvalAPI("/api/approvals");
    if (r.ok && ap.phase === "idle") {
      apPending = pickWaiting(r.body.approvals);
      // 🤖 A request brings its own screen up (flow 7), which looks at
      // the code straight away; the list waits behind it.
      if (apPending) { openApproveView(); return; }
    }
  }
  scheduleInbox();
}

const AP_ICONS = {
  ask: '<svg viewBox="0 0 24 24" width="26" height="26" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><rect x="2" y="4" width="15" height="11" rx="1.8"/><path d="M6 19h7"/><rect x="16" y="9" width="6" height="11" rx="1.5"/></svg>',
  ok: '<svg viewBox="0 0 24 24" width="26" height="26" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg>',
  no: '<svg viewBox="0 0 24 24" width="26" height="26" fill="none" stroke="currentColor" stroke-width="1.9" aria-hidden="true"><rect x="5" y="10.5" width="14" height="10" rx="2.5"/><path d="M8 10.5V8a4 4 0 0 1 8 0v2.5"/></svg>',
};

// openApproveView: the list steps aside for the approval screen, which
// fetches the code at once (no Review step: opening it is the review, and
// contributing shares nothing; the key only leaves on Allow).
function openApproveView() {
  verbs.hideVault();
  $("approve-view").classList.remove("hidden");
  paintApprover();
  $("approve-view-title").focus();
  reviewApproval().catch(() => apSet({ type: "failed" }));
}

// closeApproveView: back to the list (which looks at the inbox again).
export function closeApproveView() {
  clearTimeout(apCloseTimer);
  clearTimeout(apTimer);
  ap = { phase: "idle" };
  apKeys = null;
  apPending = null;
  $("approve-view").classList.add("hidden");
  if (vault) verbs.showVault();
  $("account-menu-btn").focus();
}

export function paintApprover() {
  const v = approverView(ap);
  const ic = $("approve-view-ic");
  const kind = ap.phase === "done" ? "ok" : (ap.phase === "declined" || ap.phase === "refused") ? "no" : "ask";
  ic.className = "approve-ic" + (kind === "ask" ? "" : " " + kind);
  ic.innerHTML = AP_ICONS[kind]; // static, in-code SVG only
  $("approve-view-title").textContent = v.title;
  for (const [id, text] of [["approve-view-note", v.note], ["approve-view-caption", v.caption],
    ["approve-view-foot", v.foot], ["approve-view-go", v.go], ["approve-view-no", v.no]]) {
    $(id).textContent = text;
    $(id).classList.toggle("hidden", !text);
  }
  const code = $("approve-view-code");
  code.classList.toggle("hidden", ap.phase !== "comparing");
  if (ap.phase === "comparing") {
    code.textContent = formatSAS(ap.code);
    code.setAttribute("aria-label", spokenSAS(ap.code));
  }
}

export function apSet(ev) {
  ap = approverStep(ap, ev);
  if (!["contributing", "revealing", "comparing", "approving"].includes(ap.phase)) { clearTimeout(apTimer); apKeys = null; }
  paintApprover();
  if (ap.phase === "expired") lookForNewer();
  // Said once, then out of the way.
  if (ap.phase === "done") apCloseTimer = setTimeout(closeApproveView, 2500);
}

export async function reviewApproval() {
  if (!apPending || ap.phase !== "idle") return;
  // Pin the commitment NOW — before our nonce goes out — and check the
  // reveal against this copy, never against anything the relay says later.
  ap = approverStep({ phase: "idle" }, { type: "review", id: apPending.id, commit: apPending.commit });
  apPending = null;
  paintApprover();
  apKeys = await newApprovalKeys();
  const r = await approvalAPI("/api/approvals/" + encodeURIComponent(ap.id) + "/contribute", "POST",
    { pub: apKeys.pub, nonce: apKeys.nonce });
  // 🤖 Replaced while our join was on its way: take up the one that did it.
  if (r.status === 404 && await moveToNewerRequest()) return;
  if (ap.phase !== "contributing") return; // answered or closed meanwhile
  if (!r.ok) { apSet({ type: r.status === 404 || r.status === 409 ? "expired" : "failed" }); return; }
  apSet({ type: "contributed" });
  apTimer = setTimeout(tickApprover, AP_POLL_MS);
}

async function tickApprover() {
  if (!["revealing", "comparing"].includes(ap.phase)) return;
  const r = await approvalAPI("/api/approvals/" + encodeURIComponent(ap.id));
  if (!["revealing", "comparing"].includes(ap.phase)) return;
  // 🤖 No code yet: a newer request beats waiting on this one, or saying it's gone.
  if ((r.status === 404 || (r.ok && !r.body.pub_n)) && ap.phase === "revealing" && await moveToNewerRequest()) return;
  if (!["revealing", "comparing"].includes(ap.phase)) return; // answered or closed meanwhile
  if (r.status === 404) { apSet({ type: "expired" }); return; }
  if (r.ok && ap.phase === "revealing" && r.body.pub_n && r.body.nonce_n) {
    const v = r.body;
    const commitOK = (await commitFor(v.pub_n, v.nonce_n)) === ap.commit;
    if (!commitOK) {
      apSet({ type: "revealed", commitOK: false });
      approvalAPI("/api/approvals/" + encodeURIComponent(ap.id), "DELETE"); // decline it for the other side
      $("approve-view-no").focus();
      return;
    }
    apSet({ type: "revealed", commitOK: true, pubN: v.pub_n,
      code: await sasFor(v.pub_n, v.nonce_n, apKeys.pub, apKeys.nonce),
      label: await openLabel(v.label, apKeys.priv) });
    // 🤖 The code, never Allow: a screen reader reads what there is to compare
    // first, and a Return or Space on its way lands on nothing.
    apShownAt = performance.now();
    $("approve-view-code").focus();
  }
  // Keep watching while comparing, so a withdrawn request doesn't linger.
  if (["revealing", "comparing"].includes(ap.phase)) apTimer = setTimeout(tickApprover, AP_POLL_MS);
}

// 🤖 moveToNewerRequest: no code yet, and something newer is waiting. The
// person started over on the new device: a reload replaced this request
// (gone, 404), or signing in again left it behind. Either way it will never
// show a code, so decline it and take up the newer one.
async function moveToNewerRequest() {
  const { id, phase } = ap; // contributing or revealing: no code on screen yet
  const r = await approvalAPI("/api/approvals");
  if (!r.ok || ap.phase !== phase || ap.id !== id) return false;
  const newer = pickNewer(r.body.approvals, id);
  if (!newer) return false;
  approvalAPI("/api/approvals/" + encodeURIComponent(id), "DELETE");
  apSet({ type: "restart" });
  apPending = newer;
  reviewApproval().catch(() => apSet({ type: "failed" }));
  return true;
}

// 🤖 lookForNewer: "That request is no longer open" is up. If the device asked
// again, say so and offer that one; the screen never moves on by itself, since
// the person was comparing the old code.
async function lookForNewer() {
  const { id } = ap;
  const r = await approvalAPI("/api/approvals");
  if (ap.phase !== "expired" || ap.id !== id) return;
  const newer = r.ok && pickNewer(r.body.approvals, id);
  if (!newer) { apTimer = setTimeout(lookForNewer, AP_POLL_MS); return; }
  ap = { ...ap, newer };
  paintApprover();
}

function showNewer() {
  if (!ap.newer) return;
  apPending = ap.newer;
  ap = { phase: "idle" };
  paintApprover();
  $("approve-view-title").focus();
  reviewApproval().catch(() => apSet({ type: "failed" }));
}

export async function approveNow() {
  if (ap.phase !== "comparing" || !dekKey || !apKeys) return;
  const keys = apKeys;
  apSet({ type: "approve" });
  try {
    const wrap = await wrapForNewDevice(dekKey, ap.pubN, keys);
    const r = await approvalAPI("/api/approvals/" + encodeURIComponent(ap.id) + "/approve", "POST", { wrap });
    apSet({ type: r.ok ? "approved" : (r.status === 404 ? "expired" : "failed") });
  } catch {
    apSet({ type: "failed" });
  }
  $("approve-view-no").focus();
}

// The second button: "Not me" says no (the other side hears "said no") and
// the screen shows "Blocked"; the closing states' "Close" goes back to the list.
export function approverSecondary() {
  const id = ap.phase === "idle" ? apPending && apPending.id : ap.id;
  if (["idle", "contributing", "revealing", "comparing"].includes(ap.phase)) {
    if (id) approvalAPI("/api/approvals/" + encodeURIComponent(id), "DELETE");
    apPending = null;
    apSet({ type: "declined" });
    $("approve-view-no").focus();
    return;
  }
  closeApproveView();
}

function stopApprovals() {
  clearTimeout(apTimer);
  clearTimeout(apInboxTimer);
  ap = { phase: "idle" };
  apKeys = null;
  apPending = null;
  clearTimeout(apCloseTimer);
  stopNewDevice();
  $("approve-view").classList.add("hidden");
  paintNewDevice();
}

// 🤖 Sign-out's devices + approvals lines (home.js signOut): drop the armed
// removal, withdraw a live request unless this browser was the one removed,
// and stop both halves' polls.
export function reset(removed) {
  armedDevice = "";
  if (!removed && nd.id && ND_LIVE.has(nd.phase)) approvalAPI("/api/approvals/" + encodeURIComponent(nd.id), "DELETE");
  stopApprovals();
}

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  $("open-devices").addEventListener("click", () => { verbs.closeAccountMenu(false); openDevices(); });
  $("locked-go").addEventListener("click", lockedGo);
  $("locked-link").addEventListener("click", () => {
    if (lockedNow.link === "codesDontMatch") codesDontMatch(); else verbs.openLockedOut("out");
  });
  $("locked-back").addEventListener("click", backToJoin);
  $("approve-view-go").addEventListener("click", () => {
    if (ap.phase === "expired") showNewer();
    if (ap.phase === "comparing" && allowCounts(apShownAt, performance.now())) approveNow();
  });
  $("approve-view-no").addEventListener("click", approverSecondary);
  // The approver's inbox only runs while the list is on screen in a visible
  // tab; coming back to the tab looks again straight away.
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible" && canApprove() && ap.phase === "idle") scheduleInbox(0);
  });
  $("devices-back").addEventListener("click", closeDevices);
  $("devices-push-on").addEventListener("click", turnOnPush);
  $("devices-push-off").addEventListener("click", turnOffPush);
  $("push-card-on").addEventListener("click", turnOnPushFromCard);
  $("push-card-later").addEventListener("click", () => {
    snooze("home_push_card_until");
    $("push-card").classList.add("hidden");
    $("account-menu-btn").focus();
  });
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
  $("unlock-nudge-later").addEventListener("click", () => {
    snooze("home_unlock_nudge_until");
    $("unlock-nudge").classList.add("hidden");
    $("account-menu-btn").focus(); // the nudge's own buttons just vanished
  });
}
