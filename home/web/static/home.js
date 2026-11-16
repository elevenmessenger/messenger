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
  kekFromPRF, generateDEK, exportDEK, importDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob, rekeyEnvelope,
} from "/static/crypto.js";
import {
  DEVICE_PREFIX, MAX_DEVICE_WRAPS, ensureDevice, loadDevice, forgetDevice, trustDEK,
  unlockWithDevice, wrapDEKForDevice, withDeviceWrap, deviceEntryOf, deviceWrapCount,
  listUnlockDevices, mergeDeviceMeta, pruneDeviceMeta, unlockCount, strandsVault, deviceLabel, askToKeepStorage,
  isTombstoned, withRemovedDevice, withoutTombstone, mergeTombstones, reconcileTombstones,
  deviceRevokeKey, deviceSessionTag, keyEntryKind,
} from "/static/devicekey.js";
import {
  commitFor, sasFor, formatSAS, spokenSAS, newApprovalKeys, sealLabel, openLabel,
  wrapForNewDevice, openHandover, newDeviceStep, approverStep,
} from "/static/approvals.js";
import {
  apiJSON, beginLogin, beginRegister, runLogin, runRegister, fetchBlob, putBlob,
  onSessionRemoved, checkRemoved, isRemovedResponse,
} from "/static/backup-core.js";
import { friendlyCeremonyError, formatCeremonyError } from "/static/ceremony-errors.js";
import {
  partitionServers, partitionArchived, setArchived, spaceRestoreURL,
  toggleStar, moveInGroup, orderServers, filterServers, soleAdminHold,
  addTombstone, clearTombstone, mergeRemoved,
  spaceLabel, spaceName, spaceDetails, deleteArmPhrase, deleteArmMatches,
} from "/static/serverlist.js";
import { mountFader } from "/static/fader.js";
import {
  parseJoinContext, validJoinReturn, stashJoinReturn, JOIN_RETURN_KEY, takeJoinReturn, peekJoinReturn, joinReturnStatus,
  lapsedJoinLine, joinSwitched, JOIN_EMAIL_KEY, stashJoinEmail, joinEmailMatches, emailFromLinkHash,
  withReturnMarks, validAltHome, forwardJoinURL, joinWhereLine, parseClaimLink,
  cleanPersonName, cleanNote,
} from "/static/joinreturn.js";
import {
  PENDING_KEYS_KEY, pendingKeysRecord, pendingKeysFor, forgetRemovedSession, REMOVED_NOTE_KEY,
} from "/static/sessionreuse.js";
import { startHomeLoader, finishHomeLoader } from "/static/bootscene.js";
import {
  currentPushState, enableApprovalPush, refreshApprovalPush, disableApprovalPush,
} from "/static/homepush.js";
import { BANDS, bandName, bandsOffered, tierForBand, regionCurrency, approxLocal, capNote } from "/static/fx.js";
import {
  PHRASE_ENTRY, derivePhrase, wrapDEKForPhrase, unwrapDEKWithPhrase, hasPhraseEntry,
  withPhraseWrap, withoutPhrase, phraseAddedAt, newAccountTag, accountTagOf, phraseUsername, makePhraseAnswer,
} from "/static/phrase.js";
import { phraseLogin, phraseRegisterer, phraseRemove, phraseError } from "/static/phraseauth.js";
import { mountPhraseCard, mountPhraseEntry } from "/static/phrasecard.js";
import { t as pt } from "/static/phrasecopy.js";

// ---- session state ----------------------------------------------------------
// The identity-vs-key split, applied to persistence (stay signed in, Option
// A): the link TOKEN outlives the tab — it also lives in localStorage with a
// 30-day rolling expiry, so a cold open lands signed in — but the DEK itself
// never does: it stays sessionStorage-only. 🤖 What persists instead is this
// browser's non-extractable device key (devicekey.js), which re-opens its
// own wrap of the DEK on a cold open — so a set-up browser lands unlocked,
// like the native apps' keychain. (The old "a stolen disk yields membership,
// never plaintext" line is deliberately relaxed to that native posture;
// sign-out deletes the device key and its wrap.)
const state = {
  get token() { return sessionStorage.getItem("home_token") || ""; },
  set token(v) {
    // 🤖 A new token is a new home session: its device-session binding
    // (bindThisDevice) hasn't happened yet.
    if (v !== this.token) sessionStorage.removeItem("home_bound");
    sessionStorage.setItem("home_token", v);
  },
  get dek() { return sessionStorage.getItem("home_dek") || ""; },
  set dek(v) { sessionStorage.setItem("home_dek", v); },
  get credId() { return sessionStorage.getItem("home_cred") || ""; },
  set credId(v) { sessionStorage.setItem("home_cred", v); },
};
let vault = null;     // { obj, keys, version } once unlocked
let dekKey = null;    // the imported CryptoKey
let device = null;    // this browser's device-key record (devicekey.js), once loaded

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
function spaceStatus(msg, kind) {
  const el = $("new-space-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
function archiveStatus(msg, kind) {
  const el = $("archive-status");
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

// Whether this home server offers self-serve space creation (set from
// /api/features). The create-a-space controls only appear when it's both
// enabled here and you're signed in.
let spacesEnabled = false;

// 🤖 Space invites (home/spaceinvite.go; mockup flow 1). An operator sends
// <home>/s/<code>[#Name]: the one door a brand-new person has to creating a
// space (otherwise you need a space first). The code is lifted off the path
// into sessionStorage at load — so it survives a same-tab sign-in round trip
// (Apple, Google…) — and the path goes back to "/". The #Name is display-
// only and never reaches a server.
const SPACE_INVITE_KEY = "home_space_invite";
let spaceInvite = (() => {
  const m = /^\/s\/([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)\/?$/.exec(location.pathname);
  if (m) {
    let name = "";
    try {
      // eslint-disable-next-line no-control-regex
      name = decodeURIComponent(location.hash.slice(1)).replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, 32);
    } catch { /* a malformed name just drops */ }
    const v = { code: m[1], name };
    try { sessionStorage.setItem(SPACE_INVITE_KEY, JSON.stringify(v)); } catch { /* this tab only */ }
    history.replaceState(null, "", "/");
    return v;
  }
  try { return JSON.parse(sessionStorage.getItem(SPACE_INVITE_KEY) || "null"); } catch { return null; }
})();
let spaceInviteOpened = false; // the create opens once per page load
function dropSpaceInvite() {
  spaceInvite = null;
  try { sessionStorage.removeItem(SPACE_INVITE_KEY); } catch { /* gone with the tab */ }
  document.querySelector("main.card").classList.remove("space-inviting");
}
// provisioned: host → row from GET /api/spaces — which listed spaces THIS
// account created, plus their entitlement. billingEnabled mirrors the
// provisioner's flag; both drive the quiet Upgrade affordance + Supporter
// badge. null = not fetched yet (fetched lazily, once per sign-in).
let provisioned = null;
let billingEnabled = false;
let billingTiers = []; // the provisioner's price book: [{key, name, label}]
// A checkout round trip lands back here with ?upgraded=<host>; consumed (once)
// by the first showVault after return.
let upgradedHost = new URLSearchParams(location.search).get("upgraded") || "";
if (upgradedHost) history.replaceState(null, "", location.pathname + location.hash);
// A pay-first create lands back with ?paidcreate=<session>&pcregion=<region>
// (Stripe fills the session id into the template). Consumed by the first
// vault render after sign-in, which claims the space into existence; a
// localStorage marker backs it up so a closed tab can still finish later.
// A DRAIN: creating a space stopped taking payment (every space is born
// free), so nothing starts a pay-first create any more — this landing stays
// only so a checkout paid just before that change still becomes its space.
let paidCreateSession = new URLSearchParams(location.search).get("paidcreate") || "";
let paidCreateRegion = new URLSearchParams(location.search).get("pcregion") || "";
if (paidCreateSession) history.replaceState(null, "", location.pathname + location.hash);
// A space's own menu deep-links here as #upgrade=<host>; consumed once the
// provisioner ledger is in hand (before sign-in it just waits in the fragment).
// Optional &band=<band> and &tier=<key> ride along (the space menu and
// Eleven's "See the paid plans" chip don't send them; shared links may).
let upgradeLinkHost = ((location.hash.match(/^#upgrade=([A-Za-z0-9.-]+)((?:&(?:band=[a-z]+|tier=[a-z0-9_-]+))*)$/) || [])[1] || "").toLowerCase();
// A link's chosen tier: highlights that card in the picker — a nudge, never
// a commitment; every card stays one tap from checkout.
let tierLink = ((location.hash.match(/[#&]tier=([a-z0-9_-]+)/) || [])[1] || "").toLowerCase();
// A shared link pre-selects an honor band (docs/pricing-bands.md § The
// picker — "click a link, get the lower price, instantly"): #band=reduced,
// ?band=reduced, or riding an #upgrade fragment. The server honours whatever
// band arrives; this only pre-selects the picker. Unknown names are ignored.
let bandLink = (() => {
  const m = location.hash.match(/[#&]band=([a-z]+)/) || location.search.match(/[?&]band=([a-z]+)/);
  const b = m ? m[1] : "";
  return BANDS.some((x) => x.key === b) ? b : "";
})();
// A demo space's countdown banner deep-links here as #claim=<host>; waits in
// the fragment through sign-in — a demo needs no account, so its claimant
// often has to create their sign-in first, and the claim resumes after.
// 🤖 The banner adds &jn=<the space's name> (display-only, untrusted — cleaned
// like the join card's) so this screen and the saved entry go by the name.
let { host: claimLinkHost, name: claimLinkName } = parseClaimLink(location.hash);
// 🤖 A space's welcome sends "Make a phrase" here as #make-phrase (the phrase
// nudge — web/static/phrasenudge.js): the card opens on the first unlocked
// list render. It parks in sessionStorage too, so a sign-in round trip that
// drops the hash (Apple, Google) doesn't lose it.
let makePhraseLink = (() => {
  if (location.hash === "#make-phrase") {
    try { sessionStorage.setItem("home_make_phrase", "1"); } catch { /* the hash alone carries it */ }
    history.replaceState(null, "", location.pathname + location.search);
    return true;
  }
  try { return sessionStorage.getItem("home_make_phrase") === "1"; } catch { return false; }
})();
// A join page sends its visitor here to sign in FIRST (#joinret=<url> — the
// signup-first join flow). The return URL parks in storage so it survives
// the anchor doors' round trips (Apple/Google leave this page and come back
// via their trampolines, dropping the hash), and the first vault render
// after sign-in sends the person straight back to finish joining instead of
// showing the space list. Guarded both ends: joinreturn.js pins the
// destination to an https /join/ path.
// 🤖 The space's name + photo ride beside it (display-only — the "Join
// <name>" heading; renderJoinCard), parked with the URL for the same reason.
// 🤖 localStorage, so the email door's magic link — which opens a NEW tab —
// still finds it (joinreturn.js § JOIN_RETURN_KEY); taken once, by
// whichever tab completes sign-in (consumeJoinReturn).
// sessionStorage: the return URL THIS tab's invite started (joinSeenHere,
// paintedJoinURL) — tab-scoped, so it survives the anchor doors' reloads.
const JOIN_TAB_KEY = "home_join_tab";
function joinStores() {
  const out = [];
  try { out.push(localStorage); } catch { /* storage denied */ }
  try { out.push(sessionStorage); } catch { /* storage denied */ } // a tab parked before the move
  return out;
}
{
  const jc = parseJoinContext(location.hash);
  if (jc && validJoinReturn(jc.url)) {
    try { localStorage.setItem(JOIN_RETURN_KEY, stashJoinReturn(jc.url, Date.now(), jc)); } catch { /* no storage — plain sign-in */ }
    try {
      sessionStorage.removeItem(JOIN_RETURN_KEY); // a newer invite supersedes a tab's older one
      sessionStorage.setItem(JOIN_TAB_KEY, jc.url);
    } catch { /* storage denied */ }
    history.replaceState(null, "", location.pathname + location.search);
  }
}
// 🤖 joinDeclined: "Not now" on the switch prompt — this tab stops joining
// (the pending invite stays for the tab that opened it).
let joinDeclined = false;
function joinContext() {
  if (!joinSeenHere || joinDeclined) return null; // see joinSeenHere
  return peekJoinReturn(joinStores(), Date.now());
}
function joinReturnURL() {
  const c = joinContext();
  return c ? c.url : "";
}
// 🤖 lapsedJoin: a pending join found past its hour ({ name }), set when the
// return is taken and painted once on the list (showVault) — the person
// gets "open your invite link again", not a silent plain list.
let lapsedJoin = null;
// 🤖 joinSeenHere: only two tabs may take a pending join — the one the
// invite itself opened (marked JOIN_TAB_KEY, tab-scoped, when it stashed),
// and one booting from the sign-in email's magic link (#email=), the new tab
// that used to lose it — and only when the join tab asked a code for that
// very address (JOIN_EMAIL_KEY; joinEmailMatches). Nothing else: a home tab left open since yesterday
// re-renders its list now and then (showVaultIfVisible), and an ordinary
// visit within the hour shouldn't be steered by a #joinret= link some other
// page opened — the worst a crafted one could then do is ride a magic-link
// sign-in to a join page the person can close (validJoinReturn's floor).
const joinSeenHere = (() => {
  const pending = joinStores().some((st) => {
    try { return !!st.getItem(JOIN_RETURN_KEY); } catch { return false; }
  });
  if (!pending) return false;
  let thisTab = false;
  try { thisTab = !!sessionStorage.getItem(JOIN_TAB_KEY) || !!sessionStorage.getItem(JOIN_RETURN_KEY); } catch { /* storage denied */ }
  if (thisTab) return true;
  const linkEmail = emailFromLinkHash(location.hash);
  if (!linkEmail) return false;
  try { return joinEmailMatches(localStorage.getItem(JOIN_EMAIL_KEY) || "", linkEmail, Date.now()); } catch { return false; }
})();
// 🤖 paintedJoinURL: the return this tab is joining — its own invite (the
// tab marker), or for the magic link's tab whatever was pending when it
// booted. The stash is shared across tabs, so another tab's invite can
// overwrite it; every point that would follow it compares first
// (joinSwitched) and ASKS rather than sending someone who thinks they're
// joining one space into another (showJoinSwitch).
let paintedJoinURL = (() => {
  if (!joinSeenHere) return "";
  try {
    const own = sessionStorage.getItem(JOIN_TAB_KEY) || "";
    if (own) return own;
  } catch { /* storage denied */ }
  const c = peekJoinReturn(joinStores(), Date.now());
  return c ? c.url : "";
})();
// joinSwitchPending: the shared stash now names a different invite than the
// one this tab is joining (null when it doesn't).
function joinSwitchPending() {
  const c = joinContext();
  return c && joinSwitched(paintedJoinURL, c.url) ? c : null;
}
// takeJoinHere consumes the pending join and this tab's bindings to it.
function takeJoinHere() {
  const t = takeJoinReturn(joinStores(), Date.now());
  try { sessionStorage.removeItem(JOIN_TAB_KEY); } catch { /* storage denied */ }
  try { localStorage.removeItem(JOIN_EMAIL_KEY); } catch { /* storage denied */ }
  return t;
}
// consumeJoinReturn: the redirect back. True = navigating; callers stop rendering.
// 🤖 The trip back carries marks the space trusts only behind its own nonce
// (joinreturn.js withReturnMarks): anon=1 for "Continue without signing in";
// otherwise home=<this origin> (so the space remembers where this person
// signs in) and key=1 when this tab holds the key that opens their list —
// the space's silent save (/enroll's session reuse) only works then. A
// fresh account's key that has no list written under it yet is parked
// for that save (sessionreuse.js § PENDING_KEYS_KEY).
// 🤖 When the space asked for it (&jp=1), the name step comes first, once:
// every way back passes through here, so this is the one place it can't be
// skipped — peeked, never taken, so the pending join survives the step. Its
// answer (joinProfile) rides the return fragment. The app path skips it: the
// app runs its own join.
let joinProfile = null;
let joinNameAnon = false;
function consumeJoinReturn({ anon = false, app = false } = {}) {
  if (!joinSeenHere) return false;
  if (joinDeclined) return false;
  // 🤖 Another tab swapped the pending invite since this tab started: ask,
  // don't follow (joinSwitched). Leaves the stash in place.
  const switched = joinSwitchPending();
  if (switched) { showJoinSwitch(switched); return true; }
  if (!app) {
    const jc = joinContext();
    if (jc && jc.askName && !joinProfile) {
      openJoinNameStep(anon);
      return true;
    }
  }
  const taken = takeJoinHere();
  if (taken.lapsed) lapsedJoin = taken.lapsed;
  if (!taken.live) return false;
  const url = taken.live.url;
  // 🤖 "Use the Eleven app instead": straight back, carrying nothing but the
  // mark — the space page hands the invite to the app.
  if (app) { location.replace(withReturnMarks(url, { app: true })); return true; }
  const key = !anon && !!(state.token && state.dek && dekKey);
  try {
    if (key && vault && vault.version === "0" && Object.keys(vault.keys || {}).length) {
      sessionStorage.setItem(PENDING_KEYS_KEY, pendingKeysRecord(state.dek, vault.keys));
    } else {
      sessionStorage.removeItem(PENDING_KEYS_KEY);
    }
  } catch { /* no storage — the save falls back to its own card */ }
  // 🤖 sole: this browser's wrap is the vault's only way in, and no phrase.
  const sole = key && !!(vault && device && deviceEntryOf(vault.keys, device) &&
    unlockCount(vault.keys) === 1 && !hasPhraseEntry(vault.keys));
  location.replace(withReturnMarks(url, { anon, key, home: location.origin, sole, profile: joinProfile }));
  return true;
}

// Ceremony options are pre-fetched so the button click reaches
// navigator.credentials.* synchronously — Safari drops the user activation
// across an intervening network await and rejects with NotAllowedError.
let loginBegin = null;
function prefetchLogin() {
  beginLogin().then((v) => { loginBegin = v; }).catch(() => { loginBegin = null; });
}
let registerBegin = null;
function prefetchRegister() {
  if (registerBegin) return;
  beginRegister().then((v) => { registerBegin = v; }).catch(() => { registerBegin = null; });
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
    vault = { obj: settled.obj, keys: settled.keys, version: cur.version };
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
  dekKey = dek;
  state.dek = await exportDEK(dek);
  device = device || await ensureDevice();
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
  device = device || await ensureDevice();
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
  device = null;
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
  device = device || await loadDevice();
  if (!device) return false;
  const dek = await unlockWithDevice(unpackBlob(got.bytes).keys, device);
  if (!dek) return false;
  let opened;
  try { opened = await openBlob(got.bytes, dek); } catch { return false; }
  dekKey = dek;
  state.dek = await exportDEK(dek);
  vault = { obj: opened.obj, keys: opened.keys, version: got.version };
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
  device = device || await ensureDevice();
  if (!device && !Object.keys(keys).length) {
    dekKey = null;
    try { sessionStorage.removeItem("home_dek"); } catch { /* nothing stored */ }
    vault = { obj: { v: 1, servers: [] }, keys: {}, version: "0" };
    stashPendingKeys();
    return;
  }
  await adoptDEK(dek);
  vault = { obj: { v: 1, servers: [] }, keys, version: "0" };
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

// ---- sign in ------------------------------------------------------------------

// All the doors disable together while any of them is mid-flight — a second
// WebAuthn request would only cancel the sheet that's already up, and a second
// door mid-code-round-trip only confuses. The passkey controls additionally
// stay off in a browser with no WebAuthn (the Apple/email doors still work).
function setSignedOutBusy(busy) {
  for (const id of ["apple-signin", "google-signin", "microsoft-signin", "github-signin",
    "email-signin", "email-send", "email-verify", "other-ways", "otherways-apple",
    "otherways-google", "otherways-microsoft", "otherways-github", "otherways-email", "otherways-phrase"]) $(id).disabled = busy;
  for (const id of ["signin", "create-passkey", "unlock-passkey", "otherways-passkey"]) {
    $(id).disabled = busy || !window.PublicKeyCredential;
  }
}

// markSignedIn records which method last signed in on this browser — this is
// deliberately the #1112 last-used marker ("passkey" | "email" | "apple").
// localStorage on purpose: it outlives the session-only tab state, and
// sign-out leaves it — a returning person is still returning. Its absence is
// also what lets the newcomers-only demo card show, so marking retires the
// card on the spot.
function markSignedIn(method) {
  try { localStorage.setItem("home_last_signin", method); } catch { /* no storage — the card just stays */ }
  $("demo-offer").classList.add("hidden");
}

// everSignedIn gates the demo card: an absent marker (or no storage at all,
// where nothing could ever have been recorded) reads as a newcomer.
function everSignedIn() {
  try { return !!localStorage.getItem("home_last_signin"); } catch { return false; }
}

// ---- the card algorithm (#1112) ------------------------------------------------

// Which doors are LIVE on this build. Google and Microsoft ship lit;
// GitHub lights per-instance below (its flow needs a server-held client
// secret, so the page's client id is the signal). A future door slots in
// the same way: a flag here + its button in the markup — no restructuring.
const DOORS = {
  apple: true,
  email: true,
  passkey: true,
  google: true,     // Android/ChromeOS's platform door (client id below)
  microsoft: true,  // Windows's platform door (client id below)
  github: false,    // set below — lit by the page's per-instance client id
  phrase: true,     // 🤖 the phrase field (phrase.go) — leads only as last-used
};
const GITHUB_CLIENT_ID =
  (document.querySelector('meta[name="github-client-id"]') || {}).content || "";
DOORS.github = !!GITHUB_CLIENT_ID && GITHUB_CLIENT_ID !== "__GITHUB_CLIENT_ID__";

// platformDefault picks the door for a browser with no last-used marker: the
// OS vendor's account, since that's the one a person most likely holds.
// userAgentData.platform where it exists (Chromium); navigator.platform + UA
// as the fallback (Safari/Firefox — iPadOS reports "MacIntel", which still
// reads apple). A platform whose door is still dark falls through to
// email-first until it ships.
function platformDefault() {
  const hints = ((navigator.userAgentData && navigator.userAgentData.platform) ||
    navigator.platform || "") + " " + navigator.userAgent;
  const door =
    /Mac|iPhone|iPad|iPod|iOS/i.test(hints) ? "apple" :
    /Android|CrOS|Chrome OS/i.test(hints) ? "google" :
    /Windows|Win32|Win64/i.test(hints) ? "microsoft" : // never bare /Win/ — "Darwin" contains it
    "email";
  return DOORS[door] ? door : "email";
}

// primaryDoor: last-used wins, else the platform default. The marker only
// counts when it names a LIVE door — a value from a newer build (say
// "google" before this build lights it) must not compose a door that isn't
// here.
function primaryDoor() {
  let last = "";
  try { last = localStorage.getItem("home_last_signin") || ""; } catch { /* no storage — platform default */ }
  return DOORS[last] ? last : platformDefault();
}

// composeCard arranges the main card: exactly ONE door — last-used when
// known, else the platform default — then the quiet "Other ways to sign in"
// link. Never a second door on the card (Paul 2026-07-19, revising #1112's
// email-always-beneath rule): every demoted door, email included, lives in
// the all-ways step. Runs at boot and again on sign-out (the marker
// survives it and may have moved).
function composeCard() {
  const primary = primaryDoor();
  const apple = $("apple-signin"), email = $("email-signin"), passkey = $("signin");
  const google = $("google-signin"), microsoft = $("microsoft-signin");
  const github = $("github-signin");
  github.classList.toggle("hidden", primary !== "github");
  apple.classList.toggle("hidden", primary !== "apple");
  google.classList.toggle("hidden", primary !== "google");
  microsoft.classList.toggle("hidden", primary !== "microsoft");
  // Promotions restyle in place: email sheds .secondary when it leads, and
  // the passkey door trades its grey link for a proper primary button.
  // Wholesale className is safe — these two never carry other classes.
  email.className = primary === "email" ? "" : "secondary hidden";
  passkey.className = primary === "passkey" ? "" : "passkey-link hidden";
  // DOM order is focus order: the one door, then the link. append MOVES the
  // existing (already-wired) nodes; hidden doors stay parked, unfocusable.
  // 🤖 The phrase door is the field itself (composePhraseDoor), not a button.
  composePhraseDoor(primary);
  if (primary === "phrase") { $("main-doors").append($("phrase-door-main"), $("other-ways")); return; }
  $("main-doors").append({ apple, email, passkey, google, microsoft, github }[primary], $("other-ways"));
}

async function signIn() {
  setSignedOutBusy(true);
  setStatus("Confirming it’s you…", "busy");
  const { token, credId, prf, proof } = await runLogin(loginBegin);
  state.token = token;
  state.credId = credId;
  noteProof(proof); // fills the confirm-step pocket (Sign-in options)
  markSignedIn("passkey");
  persistSession(token, "passkey");
  const got = await fetchBlob(token);
  if (!got) {
    // Zero spaces is a SUCCESS state, not a dead end: land in the normal
    // signed-in view, empty, with the create affordance. A PRF result lets
    // this passkey seal future saves beside this browser's own wrap (same
    // shape as createPasskey — and like there, nothing is written until
    // the first space enrols).
    await startFreshVault(prf ? async (dek) => ({ [credId]: await wrapDEK(dek, await kekFromPRF(prf)) }) : null);
    setStatus("");
    showVault();
    return;
  }
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!prf || !wrapped) {
    // 🤖 A key that signs in but can't unlock here (no PRF, or no wrap of
    // its own): signed in is still signed in. This browser's own wrap may
    // open the list; otherwise the sealed card (approve, or a phrase).
    setSignedOutBusy(false);
    setStatus("");
    if (await openWithThisDevice(got)) { showVault(); return; }
    vault = null;
    showSealedVault();
    return;
  }
  const kek = await kekFromPRF(prf);
  const dek = await unwrapDEK(wrapped, kek);
  const opened = await openBlob(got.bytes, dek);
  await adoptDEK(dek);
  vault = { obj: opened.obj, keys: opened.keys, version: got.version };
  setStatus(""); // "Signed in" is obvious — the list appearing says it
  showVault();
  // 🤖 A passkey sign-in on a new browser teaches it to open the vault on
  // its own from now on — the passkey is never needed here again.
  ensureDeviceWrap({ explicit: true }).then(showVaultIfVisible).catch(() => {});
}

// ---- create a sign-in (the up-front "Create your sign-in" action) --------------

// createPasskey registers a brand-new passkey and starts an empty vault under
// it, then lands in the (empty) spaces list like any sign-in. Reached from the
// up-front create button — quieter than Sign in, but never hidden behind a
// failed ceremony (see the header note).
async function createPasskey() {
  setSignedOutBusy(true);
  setStatus("Creating your sign-in…", "busy");
  let reg;
  try {
    reg = await runRegister(registerBegin);
  } catch (e) {
    registerBegin = null;
    prefetchRegister(); // options were spent — refresh for a retry
    if (e.message === "no-prf") {
      setStatus("This device can't protect your sign-in here (no PRF support). You can still use add-device links to move between devices.", "error");
      setSignedOutBusy(false);
      return;
    }
    throw e;
  }
  state.token = reg.token;
  state.credId = reg.credId;
  noteProof(reg.proof); // register/finish mints one too (finishCeremony)
  markSignedIn("passkey"); // register/finish is a sign-in too (#1112)
  persistSession(reg.token, "passkey");

  const kek = await kekFromPRF(reg.prf);
  // Deliberately NOT persisted: no blob is written until the first space is
  // enrolled (enroll.js starts one under this passkey + this browser).
  // Blob-existence is the server's creation-eligibility gate — "has at least
  // one space" — and an empty vault saved here would quietly turn every
  // fresh passkey into an eligible account (the + stays hidden, but the API
  // wouldn't 403).
  await startFreshVault(async (dek) => ({ [reg.credId]: await wrapDEK(dek, kek) }));
  setSignedOutBusy(false);
  setStatus("Your sign-in is ready — next time it's one tap.", "ok");
  showVault();
}

// ---- the identity anchors: Apple + email ---------------------------------------

// startAppleSignIn hands the whole page to Apple's authorize endpoint — a
// full-page navigate, no Apple JS SDK (the CSP pins scripts to self). The
// state is minted here, "web."-prefixed so the /siwa/return trampoline
// bounces back to this page instead of the native apps' custom scheme, and
// parked in sessionStorage for the return check.
// The Apple round trip's waiting face: the ambient smoke (already running
// behind the page) comes to full and a ring holds the lockup's spot — no
// brand yet; this is the wait, not the arrival. A pure opacity crossfade
// over the boot cover's classes: nothing heavy starts at tap time. The same
// face goes up pre-paint on the return leg (the #siwa= gate in index.html).
function engageSiwaCover() {
  document.documentElement.classList.add("booting", "siwa-wait");
}
function releaseSiwaCover() {
  document.documentElement.classList.remove("booting", "siwa-wait");
}

// The Apple tap's staged wait: stage-clear → (timer) the waiting face. A
// cancelled sheet never navigates, so any later input — or a bfcache
// return — releases the whole arrangement, cover included.
let applePendingTimer = 0;
let applePendingBtn = null; // whichever Apple door was pressed (main card or all-ways)
function releaseApplePending() {
  clearTimeout(applePendingTimer);
  releaseSiwaCover();
  document.querySelector("main.card").classList.remove("apple-pending");
  if (applePendingBtn) {
    applePendingBtn.disabled = false;
    applePendingBtn.classList.remove("loading");
    applePendingBtn = null;
  }
  window.removeEventListener("pointerdown", releaseApplePending, true);
  window.removeEventListener("keydown", releaseApplePending, true);
  // A cancelled trip must not leave the methods step's round-trip markers
  // behind — a stale one would misroute a LATER Apple sign-in into link mode.
  try {
    sessionStorage.removeItem("home_siwa_link");
    sessionStorage.removeItem("home_methods_return");
    sessionStorage.removeItem("home_methods_intent");
  } catch { /* nothing stored */ }
}

function startAppleSignIn(e, opts = {}) {
  // Tap: the button spins and the REST of the form fades away — the wait
  // for Apple's sheet is just the button at work. By 1.6s the sheet is up,
  // so the smoke cover takes over then; post-fingerprint there is nothing
  // left to flash. pagehide backstops fast confirms; pointer/key input or a
  // bfcache return releases a cancelled arrangement. The main card's door
  // and the all-ways step's are the same handler — the stage-clear CSS keys
  // off .loading, not an id, so it clears whichever surface is up.
  const appleBtn = e.currentTarget;
  applePendingBtn = appleBtn;
  appleBtn.disabled = true;
  appleBtn.classList.add("loading");
  document.querySelector("main.card").classList.add("apple-pending");
  applePendingTimer = setTimeout(engageSiwaCover, 1600);
  window.addEventListener("pointerdown", releaseApplePending, true);
  window.addEventListener("keydown", releaseApplePending, true);
  const rand = Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, "0")).join("");
  const st = "web." + rand;
  // The methods step's round-trip markers ride sessionStorage beside the
  // state: linkProof turns the #siwa= return into "add Apple to MY account"
  // (link:true + the stashed proof), methodsReturn routes a confirm-with-
  // Apple sign-in straight back to the step, and intent is the serialized
  // in-progress change (intentToken) so the return RESUMES it instead of
  // landing on the bare list. Set fresh or CLEARED per trip, so a stale
  // marker from an abandoned attempt can never misroute later.
  try {
    if (opts.linkProof) sessionStorage.setItem("home_siwa_link", JSON.stringify(opts.linkProof));
    else sessionStorage.removeItem("home_siwa_link");
    if (opts.methodsReturn) sessionStorage.setItem("home_methods_return", "1");
    else sessionStorage.removeItem("home_methods_return");
    if (opts.intent) sessionStorage.setItem("home_methods_intent", opts.intent);
    else sessionStorage.removeItem("home_methods_intent");
  } catch { /* no storage — the return leg lands as a plain sign-in */ }
  sessionStorage.setItem("home_siwa_state", st);
  location.href = "https://appleid.apple.com/auth/authorize" +
    "?client_id=com.elevenmessenger.signin" +
    "&redirect_uri=" + encodeURIComponent(location.origin + "/siwa/return") +
    "&response_type=code%20id_token" +
    "&response_mode=form_post" +
    "&state=" + encodeURIComponent(st);
}

// finishSiwa completes the round trip: the id_token from the return fragment
// goes to the one verifier (/api/siwa/verify), which answers exactly like a
// passkey ceremony — then the anchor-session landing sorts the outcomes. The
// pre-paint waiting face (smoke + ring, html.siwa-wait) is up the whole time;
// verify success earns the arrival: ring gives way to the Eleven lockup,
// a beat to land, then the cover lifts as the spaces screen slides up.
async function finishSiwa(idToken, backToMethods = false, intentStr = "") {
  setStatus("Confirming it’s you…", "busy");
  try {
    const res = await apiJSON("/api/siwa/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ identity_token: idToken }),
    });
    noteProof(res.proof); // fills the confirm-step pocket (Sign-in options)
    markSignedIn("apple");
    persistSession(res.token, "apple");
    await enterAnchorSession(res); // renders the landing beneath the cover
  } catch {
    if (backToMethods && state.token) {
      // A failed confirm-with-Apple: the tab's session is untouched — land
      // back on the list with the refusal (the intent was already consumed).
      await openMethods();
      methodsStatus("That Apple sign-in couldn’t be confirmed — try again.", "error");
      finishHomeLoader({ immediate: true });
      return;
    }
    // No brand moment for a sign-in that didn't happen: lift straight to
    // the signed-out card and say what went wrong.
    setStatus("That Apple sign-in couldn’t be confirmed — try again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  if (backToMethods) {
    // A confirm-with-Apple round trip (the methods step sent us): no arrival
    // pageantry — straight back to Sign-in options, proof in the pocket. A
    // persisted intent resumes the interrupted change — the add step opens
    // (or the removal re-arms) instead of landing on the bare list.
    await openMethods();
    const intent = parseIntentToken(intentStr);
    if (intent && freshProof()) runIntent(intent, freshProof());
    finishHomeLoader({ immediate: true });
    return;
  }
  anchorArrival();
}

// anchorArrival is phase two for a covered anchor sign-in (Apple's return leg,
// the email magic link): the lockup fades in over the ring's spot (~400ms),
// dwells (~450ms), then the cover lifts while the spaces screen slides up
// into place beneath it. Reduced motion: no dwell, no slide — plain fades
// (brand-in and arrive are inert under the reduce query).
function anchorArrival() {
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
  document.documentElement.classList.remove("siwa-wait"); // ring → lockup
  $("app-loading").classList.add("brand-in");
  setTimeout(() => {
    // .arrive stays on while the vault is visible — swapping the computed
    // animation-name back to .screen's live would RESTART the entry fade
    // (the after-flash); it comes off in hideVault, under display:none.
    $("vault").classList.add("arrive");
    finishHomeLoader({ immediate: true });
  }, reduced ? 0 : 850); // 400ms brand fade + 450ms dwell
}

// finishSiwaLink completes an ADD-APPLE round trip (the #siwa= return with a
// link marker): the ceremony proof stashed before leaving for Apple rode
// sessionStorage — same tab — and must still be inside its 5-minute window on
// return. The link verify never signs anyone in; this tab's own session
// (which survived the navigation) is resumed instead, and the outcome lands
// inline on the Sign-in options step.
async function finishSiwaLink(idToken, markRaw) {
  let mark = null;
  try { mark = JSON.parse(markRaw); } catch { /* mangled marker — treat as lapsed */ }
  let outcome, conflict = false;
  if (!mark || !mark.proof || !(mark.expires > Date.now())) {
    // The proof's 5-minute window lapsed during the trip — re-prompt.
    dropProof(); // the pocket mirrors the same lapsed proof
    outcome = { msg: "That took a little too long — confirm it's you again, then tap Add Apple.", kind: "error" };
  } else {
    try {
      const res = await fetch("/api/siwa/verify", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Ceremony-Proof": mark.proof },
        body: JSON.stringify({ identity_token: idToken, link: true }),
      });
      if (res.ok) {
        // The proof just verified — good for the window's remainder, so a
        // chained second add skips the confirm step.
        noteProof(mark.proof, mark.expires);
        outcome = { msg: "Apple is now a way into your account.", kind: "ok" };
      } else {
        // The server's refusals verbatim: a lapsed proof (401 — the line
        // asks to confirm again), or the 409 "that Apple ID already signs in
        // somewhere else" — the COMBINE doorway (#1098): the offer keys off
        // the status, never off message text.
        const msg = ((await res.text().catch(() => "")) || "").trim();
        conflict = res.status === 409;
        // A 409 still verified the proof (only the identity clashed); any
        // other refusal is almost always the lapsed proof — re-confirm next.
        if (conflict) noteProof(mark.proof, mark.expires); else dropProof();
        outcome = { msg: msg || "Couldn't add Apple — try again.", kind: "error" };
      }
    } catch {
      outcome = { msg: "Couldn't add Apple — try again.", kind: "error" };
    }
  }
  if (await resumeAfterLinkReturn()) {
    await openMethods();
    methodsStatus(outcome.msg, outcome.kind);
    if (conflict) {
      combine = { kind: "apple" };
      showCombineOffer("methods-status");
    }
  } else {
    // No session survived the round trip (storage cleared mid-flight) — the
    // doors, with the outcome where the visitor will read it.
    setStatus(outcome.msg, outcome.kind === "ok" ? "" : "error");
  }
  finishHomeLoader({ immediate: true });
}

// ---- the OIDC web doors (Google today; Microsoft slots in) ----------------------

// The Apple journey, generalized per oidc.go's provider table: the page
// mints the state AND a nonce (Google refuses a bare id_token request; the
// verifier checks it round-trips), departs for the provider's authorize
// endpoint, and lands back through the provider-blind /oidc/return
// trampoline as #oidc=<id_token>&state=web.<r>. Which door was opened rides
// sessionStorage (home_oidc_state), never the fragment. The pending/cover
// choreography and the methods round-trip markers are the Apple machinery,
// shared verbatim. Like Apple's client id, a provider's is a public
// identifier and lives here in code.
const GOOGLE_CLIENT_ID =
  "981276018948-b4cr3ctqi6cr9e8rs2fmqouip1hmd9iq.apps.googleusercontent.com";
const MICROSOFT_CLIENT_ID = "25874cf3-213c-4124-9641-65de8a513787";
const OIDC_WEB = {
  github: {
    display: "GitHub",
    verify: "/api/oidc/github/verify",
    // Code flow, not OIDC: no nonce; the server exchanges the code with
    // the secret it holds (github.go) and answers the same contract.
    payload: (cred) => ({ code: cred }),
    authorize: (st) => "https://github.com/login/oauth/authorize" +
      "?client_id=" + encodeURIComponent(GITHUB_CLIENT_ID) +
      "&redirect_uri=" + encodeURIComponent(location.origin + "/oidc/return") +
      "&state=" + encodeURIComponent(st),
  },
  microsoft: {
    display: "Microsoft",
    verify: "/api/oidc/microsoft/verify",
    // The "common" endpoint admits any tenant plus personal accounts —
    // oidc.go's checkIssuer handles the per-tenant iss.
    authorize: (st, nonce, sel) => "https://login.microsoftonline.com/common/oauth2/v2.0/authorize" +
      "?client_id=" + encodeURIComponent(MICROSOFT_CLIENT_ID) +
      "&redirect_uri=" + encodeURIComponent(location.origin + "/oidc/return") +
      "&response_type=id_token" +
      "&response_mode=form_post" +
      "&scope=openid" +
      "&nonce=" + encodeURIComponent(nonce) +
      "&state=" + encodeURIComponent(st) +
      (sel ? "&prompt=select_account" : ""),
  },
  google: {
    display: "Google",
    verify: "/api/oidc/google/verify",
    authorize: (st, nonce, sel) => "https://accounts.google.com/o/oauth2/v2/auth" +
      "?client_id=" + encodeURIComponent(GOOGLE_CLIENT_ID) +
      "&redirect_uri=" + encodeURIComponent(location.origin + "/oidc/return") +
      "&response_type=id_token" +
      "&response_mode=form_post" +
      "&scope=openid" +
      "&nonce=" + encodeURIComponent(nonce) +
      "&state=" + encodeURIComponent(st) +
      (sel ? "&prompt=select_account" : ""),
  },
};

function startOidcSignIn(provider, e, opts = {}) {
  // The same staged wait as the Apple tap (see startAppleSignIn): button
  // spins, stage clears, the smoke cover takes over by the time the
  // provider's page is up; any input releases a cancelled arrangement.
  const btn = e.currentTarget;
  applePendingBtn = btn;
  btn.disabled = true;
  btn.classList.add("loading");
  document.querySelector("main.card").classList.add("apple-pending");
  applePendingTimer = setTimeout(engageSiwaCover, 1600);
  window.addEventListener("pointerdown", releaseApplePending, true);
  window.addEventListener("keydown", releaseApplePending, true);
  const hex = () => Array.from(crypto.getRandomValues(new Uint8Array(16)),
    (b) => b.toString(16).padStart(2, "0")).join("");
  const st = "web." + hex();
  const nonce = hex();
  try {
    if (opts.linkProof) sessionStorage.setItem("home_siwa_link", JSON.stringify(opts.linkProof));
    else sessionStorage.removeItem("home_siwa_link");
    if (opts.methodsReturn) sessionStorage.setItem("home_methods_return", "1");
    else sessionStorage.removeItem("home_methods_return");
    if (opts.intent) sessionStorage.setItem("home_methods_intent", opts.intent);
    else sessionStorage.removeItem("home_methods_intent");
  } catch { /* no storage — the return leg lands as a plain sign-in */ }
  sessionStorage.setItem("home_oidc_state", JSON.stringify({ state: st, provider, nonce }));
  location.href = OIDC_WEB[provider].authorize(st, nonce, !!opts.select);
}

// finishOidc — finishSiwa's twin against /api/oidc/{provider}/verify: the
// same one-verifier answer (token + proof), the same anchor-session landing
// under the waiting face.
function oidcPayload(p, cred, rec) {
  return p.payload ? p.payload(cred) : { identity_token: cred, nonce: rec.nonce };
}

async function finishOidc(rec, cred, backToMethods = false, intentStr = "") {
  const p = OIDC_WEB[rec.provider];
  setStatus("Confirming it’s you…", "busy");
  try {
    const res = await apiJSON(p.verify, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(oidcPayload(p, cred, rec)),
    });
    noteProof(res.proof);
    markSignedIn(rec.provider);
    persistSession(res.token, rec.provider);
    await enterAnchorSession(res);
  } catch {
    if (backToMethods && state.token) {
      await openMethods();
      methodsStatus("That " + p.display + " sign-in couldn’t be confirmed — try again.", "error");
      finishHomeLoader({ immediate: true });
      return;
    }
    setStatus("That " + p.display + " sign-in couldn’t be confirmed — try again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  if (backToMethods) {
    await openMethods();
    const intent = parseIntentToken(intentStr);
    if (intent && freshProof()) runIntent(intent, freshProof());
    finishHomeLoader({ immediate: true });
    return;
  }
  // The landing rendered beneath the cover — this is what LIFTS it (the
  // ring gives way to the lockup, then the spaces screen). Its omission
  // stranded the first live Google sign-in on the waiting face.
  anchorArrival();
}

// finishOidcLink — finishSiwaLink's twin: the ADD round trip (link:true +
// the stashed proof). The 409 grows the same combine offer as Apple's leg —
// the prove step sends the person back through the clashing provider's own
// door (combine-oidc-go → the merge-<provider> intent).
async function finishOidcLink(rec, cred, markRaw) {
  const p = OIDC_WEB[rec.provider];
  let mark = null;
  try { mark = JSON.parse(markRaw); } catch { /* mangled marker — treat as lapsed */ }
  let outcome, conflict = false;
  if (!mark || !mark.proof || !(mark.expires > Date.now())) {
    dropProof(); // the pocket mirrors the same lapsed proof
    outcome = { msg: "That took a little too long — confirm it's you again, then tap Add " + p.display + ".", kind: "error" };
  } else {
    try {
      const res = await fetch(p.verify, {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Ceremony-Proof": mark.proof },
        body: JSON.stringify({ ...oidcPayload(p, cred, rec), link: true }),
      });
      if (res.ok) {
        // The proof just verified — good for the window's remainder, so a
        // chained second add skips the confirm step.
        noteProof(mark.proof, mark.expires);
        outcome = { msg: p.display + " is now a way into your account.", kind: "ok" };
      } else {
        const msg = ((await res.text().catch(() => "")) || "").trim();
        conflict = res.status === 409;
        // A 409 still verified the proof (only the identity clashed); any
        // other refusal is almost always the lapsed proof — re-confirm next.
        if (conflict) noteProof(mark.proof, mark.expires); else dropProof();
        outcome = { msg: msg || "Couldn't add " + p.display + " — try again.", kind: "error" };
      }
    } catch {
      outcome = { msg: "Couldn't add " + p.display + " — try again.", kind: "error" };
    }
  }
  if (await resumeAfterLinkReturn()) {
    await openMethods();
    methodsStatus(outcome.msg, outcome.kind);
    if (conflict) {
      combine = { kind: rec.provider };
      showCombineOffer("methods-status");
    }
  } else {
    setStatus(outcome.msg, outcome.kind === "ok" ? "" : "error");
  }
  finishHomeLoader({ immediate: true });
}

// finishSiwaMergeProve is the merge-apple intent's return leg: the combine
// step sent the person to Apple to prove the OTHER account is theirs. The
// id_token verifies in SIGN-IN mode, but the answer is deliberately NOT
// adopted — the absorbed account's token+proof are held in memory for the
// merge only, and this tab's own (survivor) session resumes as-is.
async function finishSiwaMergeProve(idToken) {
  let creds = null;
  try {
    const res = await apiJSON("/api/siwa/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ identity_token: idToken }),
    });
    creds = { token: res.token, proof: res.proof, expires: Date.now() + PROOF_TTL_MS };
  } catch { /* falls through to the refusal below */ }
  if (!(await resumeAfterLinkReturn())) {
    setStatus("The combine couldn't resume — sign in and try again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  await openMethods();
  if (!creds) {
    methodsStatus("That Apple sign-in couldn’t be confirmed — try combining again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  combine = { kind: "apple", absorbedToken: creds.token, absorbedProof: creds.proof, absorbedExpires: creds.expires };
  openCombineStep(); // proven — lands straight on the spaces stage
  finishHomeLoader({ immediate: true });
}

// finishOidcMergeProve — finishSiwaMergeProve's provider twin: the combine
// step sent the person to Google/Microsoft/GitHub to prove the OTHER
// account; the answer is held for the merge, never adopted.
async function finishOidcMergeProve(rec, cred) {
  const p = OIDC_WEB[rec.provider];
  let creds = null;
  try {
    const res = await apiJSON(p.verify, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(oidcPayload(p, cred, rec)),
    });
    creds = { token: res.token, proof: res.proof, expires: Date.now() + PROOF_TTL_MS };
  } catch { /* falls through to the refusal below */ }
  if (!(await resumeAfterLinkReturn())) {
    setStatus("The combine couldn't resume — sign in and try again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  await openMethods();
  if (!creds) {
    methodsStatus("That " + p.display + " sign-in couldn't be confirmed — try combining again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  combine = { kind: rec.provider, absorbedToken: creds.token, absorbedProof: creds.proof, absorbedExpires: creds.expires };
  openCombineStep(); // proven — lands straight on the spaces stage
  finishHomeLoader({ immediate: true });
}

// resumeAfterLinkReturn rebuilds the signed-in view after an add-Apple round
// trip: the tab's own session survived the navigation (sessionStorage), or
// the stay-signed-in token did (localStorage). True once a signed-in screen
// is up again; false means every session evaporated mid-trip.
async function resumeAfterLinkReturn() {
  try {
    if (state.token && state.dek) {
      const got = await fetchBlob(state.token);
      if (got) {
        dekKey = await importDEK(state.dek);
        const opened = await openBlob(got.bytes, dekKey);
        vault = { obj: opened.obj, keys: opened.keys, version: got.version };
        showVault();
        ensureDeviceWrap().then(showVaultIfVisible).catch(() => {});
        return true;
      }
    }
    const saved = state.token ? { token: state.token } : persistedSession();
    if (saved) {
      await enterAnchorSession({ token: saved.token, created: false });
      return true;
    }
  } catch { /* fall through to the doors */ }
  return false;
}

// The email door (email.go): type your address, get a 6-digit code, type it —
// find-or-create like Apple. The address goes only into the two request
// bodies; nothing here stores it. It's a card step of its own — the doors
// swap out for it, same screen-swap pattern as the signed-in screens. It can
// be entered from the main card or the all-ways step; Back returns to
// whichever surface opened it.
let emailDoorFrom = "signed-out";
function openEmailDoor() {
  emailDoorFrom = $("otherways").classList.contains("hidden") ? "signed-out" : "otherways";
  $("signed-out").classList.add("hidden");
  $("otherways").classList.add("hidden");
  $("reassure").classList.add("hidden");
  $("email-door").classList.remove("hidden");
  setStatus("");
  $("email-addr").focus();
}

// resetEmailDoor folds the door back to its address step (shared with
// signOut, so the next visitor never sees a half-finished code round trip).
function resetEmailDoor() {
  $("email-door").classList.add("hidden");
  $("email-code-form").classList.add("hidden");
  $("email-form").classList.remove("hidden");
  $("email-note").classList.remove("hidden");
  $("email-addr").value = "";
  $("email-code").value = "";
}

function closeEmailDoor() {
  resetEmailDoor();
  setStatus("");
  if (emailDoorFrom === "otherways") {
    // Back to the all-ways step; #signed-out stays hidden, so the reassure/
    // cookie/greeter visibility rules stay as the step left them.
    $("otherways").classList.remove("hidden");
    return;
  }
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
}

// ---- the all-ways step (#1112) --------------------------------------------------

// openOtherWays swaps the card to the every-door step — the same screen-swap
// pattern as the email door (hiding #signed-out is what keeps the greeter/
// cookie/reassure rules honest). Focus lands on the first door; Back hands
// it back to the link.
function openOtherWays() {
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  // The #newhere explainer follows the visible sign-in surface (revealNewhere).
  if (!$("newhere").classList.contains("hidden")) $("otherways").append($("newhere"));
  $("otherways").classList.remove("hidden");
  setStatus("");
  $("otherways-apple").focus();
}

function closeOtherWays() {
  resetOtherWays();
  setStatus("");
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
  $("other-ways").focus();
}

// resetOtherWays parks the all-ways step and re-homes the #newhere explainer
// to its markup home — shared with the arrival paths (showVault and friends),
// so signing in from the step never strands either piece.
function resetOtherWays() {
  $("otherways").classList.add("hidden");
  $("signed-out").append($("newhere"));
}

// revealNewhere shows the after-failure explainer on whichever sign-in
// surface is up — the passkey door sits on the main card only when promoted,
// so most ceremonies (and their failures) happen inside the all-ways step.
function revealNewhere() {
  ($("otherways").classList.contains("hidden") ? $("signed-out") : $("otherways"))
    .append($("newhere"));
  $("newhere").classList.remove("hidden");
}

async function sendEmailCode(e) {
  e.preventDefault();
  const email = $("email-addr").value.trim();
  setSignedOutBusy(true);
  setStatus("Sending your code…", "busy");
  // The button spins for at least a beat even when the server is instant —
  // a mail send that appears to take zero time reads as a glitch, and the
  // sudden step-swap was jarring (Paul). The floor, not a fake: the request
  // runs concurrently.
  const sendBtn = $("email-send");
  sendBtn.classList.add("loading");
  const spinFloor = new Promise((r) => setTimeout(r, 900));
  try {
    await Promise.all([apiJSON("/api/email/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email }),
    }), spinFloor]);
    // 🤖 Mid-join, bind the join to this address: the mail's magic link opens
    // a new tab, which may carry the join on only for the address asked here
    // (joinSeenHere; joinreturn.js § JOIN_EMAIL_KEY).
    if (joinReturnURL()) {
      try { localStorage.setItem(JOIN_EMAIL_KEY, stashJoinEmail(email, Date.now())); } catch { /* the code still works in this tab */ }
    }
    // The server answers the same 200 known-or-not (no enumeration), so this
    // line is honest for everyone.
    // The code step takes the address step's PLACE — not a row below it.
    setStatus("Check your email for a 6-digit code.", "");
    $("email-form").classList.add("hidden");
    $("email-note").classList.add("hidden");
    $("email-code-form").classList.remove("hidden");
    setSignedOutBusy(false);
    sendBtn.classList.remove("loading");
    $("email-code").focus();
  } catch (err) {
    setStatus(err.message || "Couldn’t send the code — try again.", "error");
    setSignedOutBusy(false);
    sendBtn.classList.remove("loading");
  }
}

async function verifyEmailCode(e) {
  e.preventDefault();
  const email = $("email-addr").value.trim();
  const code = $("email-code").value.trim();
  setSignedOutBusy(true);
  setStatus("Checking your code…", "busy");
  // Same trade as Send code, a touch longer (Paul: "it's too fast!"): the
  // button spins for a floor the verify races, so the signed-in landing
  // never swaps in before the moment has registered.
  const verifyBtn = $("email-verify");
  verifyBtn.classList.add("loading");
  const spinFloor = new Promise((r) => setTimeout(r, 1200));
  try {
    const [res] = await Promise.all([apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email, code }),
    }), spinFloor]);
    noteProof(res.proof); // fills the confirm-step pocket (Sign-in options)
    markSignedIn("email");
    persistSession(res.token, "email");
    await enterAnchorSession(res);
    setSignedOutBusy(false);
    verifyBtn.classList.remove("loading");
  } catch (err) {
    // The server's refusals are member-facing ("that code didn't work").
    setStatus(err.message || "That code didn’t work — try again.", "error");
    setSignedOutBusy(false);
    verifyBtn.classList.remove("loading");
  }
}

// finishEmailLink completes the mail's magic link (the #email= boot fragment):
// the address+code from the fragment — the very values the mail asks you to
// type — go to the ordinary /api/email/verify, so the link shares the code's
// single-use/expiry/attempt machinery and adds no auth surface of its own.
// The pre-paint waiting face is up the whole time; success lands exactly like
// the typed-code path, then earns the same arrival as Apple's return.
async function finishEmailLink(email, code) {
  setStatus("Confirming it’s you…", "busy");
  try {
    const res = await apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email, code }),
    });
    noteProof(res.proof); // fills the confirm-step pocket (Sign-in options)
    markSignedIn("email");
    persistSession(res.token, "email");
    await enterAnchorSession(res); // renders the landing beneath the cover
  } catch {
    // An expired or already-redeemed code: no brand moment — lift straight to
    // the doors and say what to do next.
    setStatus("That sign-in link has expired — request a fresh code.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  anchorArrival();
}

// enterAnchorSession lands an email/Apple sign-in. The token is held exactly
// like the passkey path holds its own (sessionStorage, this tab only); the
// ceremony proof is not kept, matching the passkey path, which only ever uses
// one transiently. An anchor authenticates but can never decrypt by itself
// (no PRF). 🤖 The KEY comes from this browser: a blob with this device's
// wrap opens silently (the cold-open stay-signed-in path lands here too);
// a fresh account (no blob) mints its DEK here, wrapped to this browser;
// only a browser with no wrap yet lands on the sealed prompt.
async function enterAnchorSession(res) {
  state.token = res.token;
  dekKey = null;
  const got = res.created ? null : await fetchBlob(res.token);
  if (got) {
    if (await openWithThisDevice(got)) {
      setStatus("");
      showVault();
      return;
    }
    vault = null;
    setStatus("");
    showSealedVault();
    return;
  }
  await startFreshVault(null);
  setStatus("");
  // 🤖 Mid-join, a fresh account gets its key made before heading back, so
  // the space's save completes silently (ensureVaultKeyForJoin).
  if (joinReturnURL()) { ensureVaultKeyForJoin("create"); return; }
  showVault();
}

// showVaultIfVisible re-renders the list after a quiet background change
// (a device wrap landing) without yanking anyone off another screen.
function showVaultIfVisible() {
  if (vault && !$("vault").classList.contains("hidden")) showVault();
}

// showSealedVault is the signed-in view for an account whose list exists but
// can't open here: the token works, the blob is real, and the DEK that opens
// it lives behind a passkey's PRF. The prompt runs the ordinary sign-in
// ceremony, which decrypts and takes over the view.
// 🤖 Mid-join it honours the pending return instead: the key step in its
// unlock form, whose unlock (signIn → showVault) and "Not now" both head
// back to the space. It used to render the sealed list and strand a
// returning Apple/email member here (only the first OPEN vault render
// redirected).
function showSealedVault({ forApproval = false } = {}) {
  if (joinReturnURL() && !forApproval) { ensureVaultKeyForJoin("unlock"); return; }
  // 🤖 A join that lapsed before sign-in finished says so here too.
  if (joinSeenHere && !joinDeclined && !joinReturnURL()) {
    const t = takeJoinHere();
    if (t.lapsed) lapsedJoin = t.lapsed;
  }
  if (lapsedJoin) setStatus(joinLapsedLine(), "error");
  hideJoinSteps();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor(); // arriving from the email door hides it
  resetOtherWays(); // …and from the all-ways step likewise
  resetPhraseStep(); // 🤖 …and from the phrase door
  $("vault").classList.remove("hidden");
  $("open-create").classList.add("hidden");
  $("space-search").classList.add("hidden");
  $("spaces").textContent = "";
  $("devices").classList.add("hidden");
  $("unlock-nudge").classList.add("hidden");
  $("signout-guard").classList.add("hidden");
  $("approve-card").classList.add("hidden");
  $("vault-sealed").classList.remove("hidden");
  $("sealed-phrase-slot").classList.add("hidden");
  $("sealed-phrase-cancel").classList.add("hidden");
  paintNewDevice();
  paintSealedOptions(); // 🤖 F: the phrase option only when the vault has one
}

// ---- 🤖 sign-in-first invites --------------------------------------------------
//
// A space's invite link lands here (#joinret=…) BEFORE anything is claimed:
// docs/onboarding-and-home-server.md § Sign-in-first invites. The card keeps
// its one-door rule (last-used, else the platform's own account) under a
// "Join <name>" heading, and a "…" menu holds the two ways that aren't
// signing in here. Once signed in, the key step (ensureVaultKeyForJoin) runs
// where it's needed, then consumeJoinReturn heads back to the space.

// renderJoinCard dresses the signed-out card for a pending join. The name and
// photo are untrusted (anyone can craft the link): textContent and a
// validated data: URI only.
// 🤖 The space goes by its NAME and photo here, never its address (Paul,
// 2026-11-05). The anti-spoofing guard that used to be an always-on host line
// is now joinWhereLine: silent for an Eleven-hosted space (every page there is
// Eleven's own, so the sqid address told a person nothing), one quiet line for
// a custom-domain or self-hosted space — the case where a crafted name could
// front a page Eleven doesn't vouch for, and the address is worth a glance.
function renderJoinCard() {
  const c = joinContext();
  if (!c) return;
  if (joinSwitched(paintedJoinURL, c.url)) { showJoinSwitch(c); return; } // ask first
  if (!paintedJoinURL) paintedJoinURL = c.url;
  document.querySelector("main.card").classList.add("joining");
  $("join-head").classList.remove("hidden");
  $("join-title").textContent = c.name ? "Join " + c.name : "Join a space";
  if (c.icon) {
    $("join-photo").src = c.icon; // validated data:image URI (joinreturn.js); never markup
    $("join-photo").alt = c.name; // "" (decorative) when there's no name to give it
  }
  $("join-sub").textContent = c.name
    ? "Sign in to join, and you’ll head straight back to " + c.name + "."
    : "Sign in to join, and you’ll head straight back to the space.";
  $("join-sub").classList.remove("hidden");
  const where = joinWhereLine(c.url);
  $("join-where").textContent = where;
  $("join-where").classList.toggle("hidden", !where);
  $("join-more-wrap").classList.remove("hidden");
  // 🤖 A join-link request (askNote) can't be handed to the apps yet: they
  // don't knock (docs/open-join-links.md § Slices), so it stays in the browser.
  $("join-in-app").classList.toggle("hidden", !appRunsHere() || !!c.askNote);
  $("join-anon-note").textContent = "Without signing in, your access to " + joinName() +
    " lives only in this browser. If it’s cleared or lost, you’ll need a new invite to get back in.";
  $("demo-offer").classList.add("hidden");
}

// 🤖 appRunsHere: is this a device the Eleven app runs on (iPhone, iPad,
// Mac)? A page can't see installed apps, only the device — the same read as
// the messenger's ui.js appOfferFor (iPadOS Safari reports itself as a Mac;
// only its touch points give it away).
function appRunsHere() {
  const ua = navigator.userAgent || "";
  if (/iphone|ipod|ipad/i.test(ua)) return true;
  return /macintosh/i.test(ua); // a Mac, or an iPad asking for the desktop site
}

// joinName is the space as the join steps' prose names it: the link's name,
// else a neutral "this space" — never the address.
function joinName() {
  const c = joinContext();
  return c ? (c.name || "this space") : "";
}

// The join steps swap the card like every other step (the doors hide, the
// step shows, focus lands on its heading); Back reverses it.
const JOIN_STEPS = ["join-anon-step", "join-elsewhere-step", "join-key-step", "join-switch-step", "join-name-step"];
function hideJoinSteps() {
  for (const id of JOIN_STEPS) $(id).classList.add("hidden");
}
function openJoinStep(stepId, titleId) {
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  hideJoinSteps();
  setStatus("");
  $(stepId).classList.remove("hidden");
  $(titleId).focus();
}
function closeJoinStep(stepId) {
  $(stepId).classList.add("hidden");
  $("join-elsewhere-status").textContent = "";
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
  $("join-more-btn").focus();
}

// The "…" menu: same hand-built menu semantics as the account menu — focus
// moves in on open and back to the button on a keyboard close; Escape and
// click-outside close it; arrow keys walk its two items.
let joinMenuPointerOpen = false;
function joinMenuOpen() {
  return !$("join-more-menu").classList.contains("hidden");
}
function openJoinMenu() {
  $("join-more-menu").classList.toggle("pointer-open", joinMenuPointerOpen);
  joinMenuPointerOpen = false;
  $("join-more-menu").classList.remove("hidden");
  $("join-more-btn").setAttribute("aria-expanded", "true");
  $("join-anon").focus();
  addEventListener("pointerdown", joinMenuOutside, true);
  addEventListener("keydown", joinMenuKey, true);
}
function closeJoinMenu(refocus) {
  if (!joinMenuOpen()) return;
  $("join-more-menu").classList.add("hidden");
  $("join-more-btn").setAttribute("aria-expanded", "false");
  removeEventListener("pointerdown", joinMenuOutside, true);
  removeEventListener("keydown", joinMenuKey, true);
  if (refocus) $("join-more-btn").focus();
}
function joinMenuOutside(e) {
  if (!e.target.closest || !e.target.closest("#join-more-wrap")) closeJoinMenu(false);
}
function joinMenuKey(e) {
  if (e.key === "Escape") { e.preventDefault(); closeJoinMenu(true); return; }
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault();
    ($(document.activeElement && document.activeElement.id === "join-anon" ? "join-elsewhere" : "join-anon")).focus();
  }
}

// "Sign in somewhere else": hand the same return to another Eleven sign-in
// server. Only a bare https origin is accepted (joinreturn.js validAltHome) —
// the address is the person's own typing, and it only ever becomes the ROOT
// of that server's sign-in page. That server adds home=<itself> on the way
// back, so the space remembers it for this person.
function goSignInElsewhere(e) {
  e.preventDefault();
  const status = $("join-elsewhere-status");
  const alt = validAltHome($("join-elsewhere-addr").value);
  if (!alt) {
    status.className = "status error";
    status.textContent = "Enter the server’s web address, like home.example.com.";
    $("join-elsewhere-addr").focus();
    return;
  }
  if (alt === location.origin) {
    status.className = "status error";
    status.textContent = "That’s this page — sign in here instead.";
    return;
  }
  const c = joinContext();
  if (!c) { closeJoinStep("join-elsewhere-step"); return; }
  status.className = "status busy";
  status.textContent = "Taking you there…";
  $("join-elsewhere-go").disabled = true;
  // assign, and the return stays parked here: Back from the other server
  // lands on a join card that still works (the stash's hour TTL bounds it).
  location.assign(forwardJoinURL(alt, c));
}

// ensureVaultKeyForJoin — the join path's key step. The ONE place a join
// decides how the person's encrypted list gets a key on this device.
//
// Why it exists: Apple / Google / Microsoft / GitHub / email sign-ins prove
// WHO you are but can never decrypt — only a passkey's PRF-derived key opens
// the list (the identity-vs-key split, header note; the server never holds a
// usable key). Without a key in this tab the space's save can't complete
// silently, so a fresh joiner used to meet /enroll's full card mid-join.
//   mode "create" — fresh account, no list yet: make this account's first
//     key now. The register options are fetched WITH the sign-in's fresh
//     ceremony proof, so the new credential attaches to THIS account
//     (webauthn.go registerBegin) — never a second one.
//   mode "unlock" — a sealed list exists: the ordinary unlock (signIn),
//     which lands in showVault → consumeJoinReturn.
// Either way "Not now" (and every failure) still heads back to the space:
// the claim happens, and Eleven's welcome conversation offers the save later.
//
// 🤖 With the device-held key (devicekey.js — passkeys optional) the step is
// normally QUIET: a sign-in alone now holds the key on this browser.
//   "create" — enterAnchorSession already minted the fresh account's DEK
//     here, wrapped to this browser (startFreshVault): nothing to ask, head
//     straight back; consumeJoinReturn parks the wraps, and the space's save
//     writes the first list silently (enroll.js startVaultHere).
//   "unlock" — enterAnchorSession already tried this browser's own wrap, so
//     reaching here means it genuinely can't open the list yet.
// What's left of the old step is the fallback: "create" when this browser
// can't keep a key (IndexedDB blocked → no DEK was minted), and "unlock".
let joinKeyBegin = null;
function ensureVaultKeyForJoin(mode) {
  const switched = joinSwitchPending(); // 🤖 another tab's invite: ask first
  if (switched) { showJoinSwitch(switched); return; }
  if (mode === "create" && dekKey && vault) { consumeJoinReturn(); return; }
  const ceremonyOK = !!window.PublicKeyCredential;
  // No way to make or open a key here (no WebAuthn; or a cold-opened session
  // with no fresh proof to attach a key to this account): head back without
  // one rather than strand them. (🤖 "unlock" without WebAuthn still has
  // approve-from-device, so only "create" bails.)
  if (mode === "create" && (!ceremonyOK || !freshProof())) { consumeJoinReturn(); return; }
  renderJoinCard(); // the heading, in case this is a cold open
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  hideVault();
  hideJoinSteps();
  const name = joinName();
  if (mode === "create") {
    $("join-key-note").textContent = "Keep your access to " + name + " safe on this device. " +
      "Your device will ask you to confirm with Face ID, Touch ID or your screen lock — then you can get back in from anywhere you sign in.";
    $("join-key-go").textContent = "Continue";
    joinKeyBegin = null;
    apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": freshProof() } })
      .then((v) => { joinKeyBegin = v; })
      .catch(() => { joinKeyBegin = null; });
  } else {
    $("join-key-note").textContent = "Unlock your spaces on this device to finish joining " + name +
      ". Approve it from a device you already use, or confirm it’s you here.";
    $("join-key-go").textContent = "Unlock";
    if (!loginBegin) prefetchLogin();
  }
  // 🤖 Rung 3 for the join: a device where the list already opens can
  // approve this browser (approvals.js). The approval lands in showVault,
  // which heads back to the space like any unlock (consumeJoinReturn).
  $("join-key-approve").classList.toggle("hidden", mode !== "unlock");
  $("join-key-go").onclick = () => (mode === "create" ? createJoinKey() : unlockForJoin());
  $("join-key-go").classList.toggle("hidden", !ceremonyOK);
  $("join-key-go").disabled = false;
  $("join-key-skip").disabled = false;
  joinKeyStatus("", "");
  $("join-key-step").classList.remove("hidden");
  $("join-key-title").focus();
}

// 🤖 openJoinNameStep: onboarding flow 2's one shared screen — "How should
// <space> see you?" — reached from every door, signed in or not (anon is
// remembered for the trip back). A join-link request (&jq=1) adds a note for
// the admins and says plainly that an admin lets people in. Nothing typed
// here touches this server: it's handed to the space in the return fragment,
// which publishes the name locked under its own key.
function openJoinNameStep(anon) {
  joinNameAnon = anon;
  const c = joinContext() || {};
  renderJoinCard();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  hideVault();
  hideJoinSteps();
  setStatus("");
  const name = joinName();
  $("join-name-title").textContent = "How should " + name + " see you?";
  $("join-name-sub").textContent = c.askNote
    ? "An admin lets new people in. Tell them who you are."
    : "Only people in " + name + " see this. You can change it any time.";
  $("join-note-wrap").classList.toggle("hidden", !c.askNote);
  $("join-name-go").textContent = c.askNote ? "Ask to join" : (c.name ? "Join " + c.name : "Join");
  $("join-name-go").disabled = false;
  $("join-name-status").textContent = "";
  $("join-name-step").classList.remove("hidden");
  $("join-name-title").focus();
}

// 🤖 The return is parked for an hour (joinreturn.js). If it lapses mid-step,
// every "head back" would be a silent no-op — so instead of a dead button,
// land them signed in on their spaces with a line saying how to finish.
// 🤖 Named when the lapsed stash still says which space (lapsedJoinLine).
function joinLapsedLine() {
  const line = lapsedJoinLine(lapsedJoin ? lapsedJoin.name : "");
  lapsedJoin = null; // said once
  return line;
}
function joinLapsed() {
  const line = joinLapsedLine(); // before showVault, which would say it too
  hideJoinSteps();
  document.querySelector("main.card").classList.remove("joining");
  $("join-head").classList.add("hidden");
  if (vault) showVault(); else showSealedVault();
  setStatus(line, "error");
}

// 🤖 joinTakenElsewhere: another home tab (typically the email's magic link)
// finished signing in and took the pending join back to the space. This
// tab's join card would otherwise sit there inviting a second sign-in that
// can no longer finish anything — say where the person went instead.
function joinTakenElsewhere() {
  if (!document.querySelector("main.card").classList.contains("joining")) return;
  if (state.token) return; // signed in here: this tab's own render decides
  hideJoinSteps();
  document.querySelector("main.card").classList.remove("joining");
  $("join-head").classList.add("hidden");
  setStatus("You carried on joining in another tab. You can close this one.", "ok");
}

// 🤖 showJoinSwitch: the shared stash now names a different invite than the
// one this tab set out to join (another tab opened it). Following it would
// send someone who thinks they're joining A into B — so ask, inline. The
// name is untrusted (link-supplied): textContent only.
let joinSwitchCtx = null;
function showJoinSwitch(ctx) {
  joinSwitchCtx = ctx;
  hideJoinSteps();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  if (state.token) hideVault();
  setStatus("");
  const name = ctx.name || "another space";
  $("join-switch-note").textContent = "Another invite was opened in another tab, to join " + name +
    ". Join " + name + " instead?";
  $("join-switch-go").textContent = ctx.name ? "Join " + ctx.name : "Join that space";
  $("join-switch-step").classList.remove("hidden");
  $("join-switch-title").focus();
}
// Yes: this tab now joins the new invite — onwards (signed in) or back to
// the card for it (not yet signed in, which keeps the door choice theirs).
function acceptJoinSwitch() {
  const ctx = joinSwitchCtx;
  joinSwitchCtx = null;
  $("join-switch-step").classList.add("hidden");
  if (!ctx) return;
  paintedJoinURL = ctx.url;
  try { sessionStorage.setItem(JOIN_TAB_KEY, ctx.url); } catch { /* storage denied */ }
  if (state.token) {
    if (!consumeJoinReturn()) joinLapsed();
    return;
  }
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
  renderJoinCard();
}
// Not now: this tab stops joining; the invite stays pending for its own tab.
function declineJoinSwitch() {
  joinSwitchCtx = null;
  joinDeclined = true;
  try { sessionStorage.removeItem(JOIN_TAB_KEY); } catch { /* storage denied */ }
  $("join-switch-step").classList.add("hidden");
  document.querySelector("main.card").classList.remove("joining");
  $("join-head").classList.add("hidden");
  if (state.token) {
    if (vault) showVault(); else showSealedVault();
    return;
  }
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
}

function joinKeyStatus(msg, kind) {
  const el = $("join-key-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// createJoinKey: the "create" half — register a credential on THIS account
// (proof-carrying options), derive its key, start the vault in memory, and
// head back. Like createPasskey, no list is written here (an empty one would
// pass the creation gate); consumeJoinReturn parks the wrapped key so the
// space's save writes the first list itself.
async function createJoinKey() {
  $("join-key-go").disabled = true;
  joinKeyStatus("Waiting for your device…", "busy");
  let begin = joinKeyBegin;
  joinKeyBegin = null; // ceremony options are single-use
  try {
    if (!begin) {
      const proof = freshProof();
      if (!proof) { if (!consumeJoinReturn()) joinLapsed(); return; } // the window lapsed — go on without
      begin = await apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } });
    }
    const reg = await runRegister(begin);
    noteProof(reg.proof);
    state.credId = reg.credId;
    const kek = await kekFromPRF(reg.prf);
    await startFreshVault(async (dek) => ({ [reg.credId]: await wrapDEK(dek, kek) }));
    joinKeyStatus("Done — taking you back…", "ok");
    // A beat so the success registers.
    setTimeout(() => { if (!consumeJoinReturn()) joinLapsed(); }, 700);
  } catch (e) {
    // Ready a retry; "Not now" stays right there.
    const proof = freshProof();
    if (proof) {
      apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } })
        .then((v) => { joinKeyBegin = v; }).catch(() => { joinKeyBegin = null; });
    }
    joinKeyStatus(e && e.message === "no-prf"
      ? "This device can’t keep your access safe here — tap Not now to carry on."
      : formatCeremonyError(e, "create"), "error");
    $("join-key-go").disabled = false;
  }
}

// unlockForJoin: the "unlock" half — the ordinary sign-in ceremony, which on
// success renders the vault and so heads back (showVault → consumeJoinReturn).
async function unlockForJoin() {
  $("join-key-go").disabled = true;
  try {
    await signIn();
  } catch (e) {
    onSignInError(e);
  } finally {
    $("join-key-go").disabled = false;
  }
}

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
  device = null;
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
  vault = null;
  dekKey = null;
  provisioned = null; // the ledger read is per-sign-in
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
  resetPhraseStep();
  if (phraseEntry) phraseEntry.reset(); // no phrase lingers in the page
  pendingAccountTag = "";
  sealedInfo = { phrase: false, passkey: null };
  armedPhraseRemove = false;
  armedDevice = "";
  if (!removed && nd.id && ND_LIVE.has(nd.phase)) approvalAPI("/api/approvals/" + encodeURIComponent(nd.id), "DELETE");
  stopApprovals();
  resetMethodsSteps();
  pendingIntent = null;
  combine = null;
  anchors = null;
  armedRemove = "";
  dropProof(); // proofs are per-person, never per-browser
  archiving = null;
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

function devicesStatus(msg, kind) {
  const el = $("devices-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

function openDevices() {
  hideVault();
  armedDevice = "";
  armedPhraseRemove = false;
  devicesStatus("");
  devicesFlash("");
  loadPmAnchors(); // 🤖 the password-manager group fills in as it arrives
  $("devices").classList.remove("hidden");
  renderDevices();
  $("devices-title").focus();
}

function closeDevices() {
  armedDevice = "";
  $("devices").classList.add("hidden");
  if (vault) showVault(); else showSealedVault();
}

// startAddUnlock is every "Add another way to unlock" button: today that's
// a new passkey (in a password manager or on a security key), through the
// Sign-in options step family — which confirms it's you first when needed.
function startAddUnlock() {
  hideVault();
  $("devices").classList.add("hidden");
  $("unlock-nudge").classList.add("hidden");
  $("signout-guard").classList.add("hidden");
  passkeyFlavour = "unlock"; // 🤖 E's words, and Back returns to Ways to unlock
  startAddPasskey();
}

function renderDevices() {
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
async function turnOnPush() {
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
async function turnOffPush() {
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
  sub.textContent = d.current ? "This browser" : (d.added ? methodAdded(Math.floor(d.added / 1000)) : "");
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
      vault = { obj: next.obj, keys: next.keys, version: v };
      return had;
    }
  }
  throw new Error("Couldn’t remove that device — try again.");
}

// startSignOut is the account menu's Sign out (and "This browser"'s row in
// Your devices): when this browser is the ONLY thing that opens the saved
// list, signing out would lock it for good — so ask first, inline.
function startSignOut() {
  closeAccountMenu(false);
  if (soleUnlockIsThisBrowser()) {
    if (!$("devices").classList.contains("hidden")) closeDevices();
    $("unlock-nudge").classList.add("hidden");
    $("signout-guard").classList.remove("hidden");
    $("signout-guard-add").classList.toggle("hidden", !window.PublicKeyCredential);
    ($("signout-guard-add").classList.contains("hidden") ? $("signout-guard-cancel") : $("signout-guard-add")).focus();
    return;
  }
  signOutWithBeat();
}

// The nudge shows while exactly one thing — this browser — can open the
// saved list. 🤖 It leads with "Make a phrase" (H); "Not now" snoozes it for
// 30 days on this browser (decision 5).
const NUDGE_SNOOZE_MS = 30 * 24 * 60 * 60 * 1000;
function nudgeSnoozed() {
  try { return Number(localStorage.getItem("home_unlock_nudge_until") || "0") > Date.now(); } catch { return false; }
}
function soleUnlockIsThisBrowser() {
  return !!(vault && dekKey && vault.version !== "0" && device &&
    deviceEntryOf(vault.keys, device) && unlockCount(vault.keys, livePasskeys) === 1);
}
function paintUnlockNudge() {
  $("unlock-nudge").classList.toggle("hidden", !soleUnlockIsThisBrowser() || nudgeSnoozed());
}

// ---- approve from a device you already use (🤖 rung 3 — approvals.js) ------------
//
// Two halves on one page. A SEALED browser (signed in, no key) asks: it opens
// a request, shows the code, and adopts the DEK only once the person taps
// "The codes match" AND the other device approved. An UNLOCKED browser
// notices the request (a poll while the list is on screen; 🤖 an approval
// push from home — homepush.js — only makes it look sooner; no push infra
// yet), pins the request's commitment BEFORE contributing, shows the code,
// and on "Approve" wraps the DEK to the new browser's key. The relay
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
      deviceRemoved();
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
let nd = { phase: "idle" };
let ndKeys = null;
let ndTimer = 0;
let ndClaiming = false;
let ndBusyNote = false; // the relay said "too many requests" — say wait, not "went wrong"
const ND_LIVE = new Set(["waiting", "comparing", "claiming"]);

function paintNewDevice() {
  const box = $("approve-new");
  const title = $("approve-new-title");
  const code = $("approve-new-code");
  const match = $("approve-new-match");
  const cancel = $("approve-new-cancel");
  const live = ND_LIVE.has(nd.phase);
  box.classList.toggle("hidden", nd.phase === "idle" || nd.phase === "cancelled" || nd.phase === "done");
  // 🤖 F: "Use a secure phrase" only when the vault carries a phrase wrap
  // (decision 4); the password-manager link only when it carries a key's.
  // The phrase field, once unfolded, has the card to itself (Cancel folds it).
  const phraseOpen = !$("sealed-phrase-slot").classList.contains("hidden");
  $("approve-start").classList.toggle("hidden", live || phraseOpen);
  $("sealed-phrase").classList.toggle("hidden", live || phraseOpen || !sealedInfo.phrase);
  $("unlock-passkey").classList.toggle("hidden",
    live || phraseOpen || !window.PublicKeyCredential || sealedInfo.passkey === false);
  code.classList.toggle("hidden", nd.phase !== "comparing");
  match.classList.toggle("hidden", !(nd.phase === "comparing" && !nd.confirmed));
  // Mid-join, a finished attempt also gets a way back to the join's step.
  const joining = !!joinReturnURL();
  cancel.classList.toggle("hidden", live ? nd.phase === "claiming" : !(joining && nd.phase !== "idle"));
  cancel.textContent = live ? "Cancel" : "Back";
  if (nd.code) {
    code.textContent = formatSAS(nd.code);
    code.setAttribute("aria-label", spokenSAS(nd.code));
  }
  title.textContent = {
    waiting: "On a device where your spaces already open, go to the Eleven home page. It will ask to approve this browser.",
    comparing: nd.confirmed ? "Now approve this browser on your other device." : "Check the code matches on both screens.",
    claiming: "Opening your spaces…",
    declined: "That wasn’t approved. You can ask again.",
    expired: "That request timed out. You can ask again.",
    failed: ndBusyNote ? "Too many tries just now — wait a minute, then ask again." : "Something went wrong. You can ask again.",
  }[nd.phase] || "";
  $("approve-start").textContent = nd.phase === "idle" || nd.phase === "cancelled"
    ? "Approve from a device you already use" : "Ask again";
}

function ndSet(ev) {
  nd = newDeviceStep(nd, ev);
  paintNewDevice();
  if (!ND_LIVE.has(nd.phase)) { clearTimeout(ndTimer); ndKeys = null; }
  if (nd.phase === "claiming") claimApproval();
}

async function startApproval() {
  stopNewDevice();
  nd = newDeviceStep({ phase: "idle" }, { type: "restart" });
  paintNewDevice();
  $("approve-start").disabled = true;
  try {
    ndKeys = await newApprovalKeys();
    const r = await approvalAPI("/api/approvals", "POST", { commit: await commitFor(ndKeys.pub, ndKeys.nonce) });
    ndBusyNote = r.status === 429;
    if (!r.ok) { ndSet({ type: "failed" }); return; }
    ndSet({ type: "opened", id: r.body.id });
    $("approve-new-cancel").focus();
    ndTimer = setTimeout(tickNewDevice, 2000);
  } finally {
    $("approve-start").disabled = false;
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
      $("approve-new-match").focus();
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
    await adoptDEK(dek);
    vault = { obj: opened.obj, keys: opened.keys, version: got.version };
    ndSet({ type: "claimed" });
    showVault();
    vaultStatus("Approved — this browser can open your spaces now.", "ok");
    ensureDeviceWrap({ explicit: true }).then(showVaultIfVisible).catch(() => {});
  } catch {
    ndSet({ type: "failed" });
  } finally {
    ndClaiming = false;
    ndKeys = null;
  }
}

function cancelNewDevice() {
  if (nd.id && ND_LIVE.has(nd.phase)) approvalAPI("/api/approvals/" + encodeURIComponent(nd.id), "DELETE");
  ndSet({ type: "cancelled" });
  // Started from the join's key step: go back to it, not a bare sealed list.
  if (joinReturnURL()) { ensureVaultKeyForJoin("unlock"); return; }
  $("approve-start").focus();
}

function stopNewDevice() {
  clearTimeout(ndTimer);
  nd = { phase: "idle" };
  ndKeys = null;
}

// The approving side.
let ap = { phase: "idle" };
let apKeys = null;
let apPending = null; // the waiting request on offer: { id, commit }
let apTimer = 0;
let apInboxTimer = 0;
const AP_POLL_MS = 2000;
const AP_INBOX_MS = 15000;

// canApprove: an unlocked, SAVED list on screen in a visible tab.
function canApprove() {
  return !!(vault && dekKey && vault.version !== "0" && state.token &&
    !$("vault").classList.contains("hidden") && document.visibilityState === "visible");
}

function scheduleInbox(ms = AP_INBOX_MS) {
  clearTimeout(apInboxTimer);
  apInboxTimer = setTimeout(checkInbox, ms);
}

async function checkInbox() {
  clearTimeout(apInboxTimer);
  if (!canApprove()) return; // resumes on the next showVault / visibilitychange
  if (ap.phase === "idle") {
    const r = await approvalAPI("/api/approvals");
    if (r.ok && ap.phase === "idle") {
      const item = (r.body.approvals || []).find((x) => x.state === "waiting");
      apPending = item ? { id: item.id, commit: item.commit } : null;
      paintApprover();
    }
  }
  scheduleInbox();
}

function paintApprover() {
  const card = $("approve-card");
  const title = $("approve-card-title");
  const note = $("approve-card-note");
  const code = $("approve-card-code");
  const go = $("approve-card-go");
  const no = $("approve-card-no");
  const show = ap.phase !== "idle" || !!apPending;
  card.classList.toggle("hidden", !show || !vault || !dekKey);
  if (!show) return;
  const label = ap.label || "the other browser";
  const view = {
    idle: ["A browser is asking to open your spaces", "Only approve it if you’re signing in there right now.", "Review", "Not me"],
    contributing: ["Getting the code…", "", "", "Cancel"],
    revealing: ["Getting the code…", "Keep the other browser open — its code appears in a moment.", "", "Cancel"],
    comparing: ["Approve " + label + "?", "Check the code matches on both screens.", "Approve", "Don’t approve"],
    approving: ["Approving…", "", "", ""],
    done: [label + " can open your spaces now.", "", "", "Done"],
    refused: ["Don’t approve this request", "It doesn’t match what this device saw, so it may not be from you.", "", "Dismiss"],
    declined: ["Not approved.", "", "", "Done"],
    expired: ["That request is no longer open.", "", "", "Done"],
    failed: ["Something went wrong. Nothing was shared.", "", "", "Done"],
  }[ap.phase] || ["", "", "", "Done"];
  title.textContent = view[0];
  note.textContent = view[1];
  note.classList.toggle("hidden", !view[1]);
  go.textContent = view[2];
  go.classList.toggle("hidden", !view[2]);
  no.textContent = view[3];
  no.classList.toggle("hidden", !view[3]);
  code.classList.toggle("hidden", ap.phase !== "comparing");
  if (ap.phase === "comparing") {
    code.textContent = formatSAS(ap.code);
    code.setAttribute("aria-label", spokenSAS(ap.code));
  }
}

function apSet(ev) {
  ap = approverStep(ap, ev);
  if (!["contributing", "revealing", "comparing", "approving"].includes(ap.phase)) { clearTimeout(apTimer); apKeys = null; }
  paintApprover();
}

async function reviewApproval() {
  if (!apPending || ap.phase !== "idle") return;
  // Pin the commitment NOW — before our nonce goes out — and check the
  // reveal against this copy, never against anything the relay says later.
  ap = approverStep({ phase: "idle" }, { type: "review", id: apPending.id, commit: apPending.commit });
  apPending = null;
  paintApprover();
  apKeys = await newApprovalKeys();
  const r = await approvalAPI("/api/approvals/" + encodeURIComponent(ap.id) + "/contribute", "POST",
    { pub: apKeys.pub, nonce: apKeys.nonce });
  if (!r.ok) { apSet({ type: r.status === 404 || r.status === 409 ? "expired" : "failed" }); return; }
  apSet({ type: "contributed" });
  apTimer = setTimeout(tickApprover, AP_POLL_MS);
}

async function tickApprover() {
  if (!["revealing", "comparing"].includes(ap.phase)) return;
  const r = await approvalAPI("/api/approvals/" + encodeURIComponent(ap.id));
  if (!["revealing", "comparing"].includes(ap.phase)) return;
  if (r.status === 404) { apSet({ type: "expired" }); return; }
  if (r.ok && ap.phase === "revealing" && r.body.pub_n && r.body.nonce_n) {
    const v = r.body;
    const commitOK = (await commitFor(v.pub_n, v.nonce_n)) === ap.commit;
    if (!commitOK) {
      apSet({ type: "revealed", commitOK: false });
      approvalAPI("/api/approvals/" + encodeURIComponent(ap.id), "DELETE"); // decline it for the other side
      $("approve-card-no").focus();
      return;
    }
    apSet({ type: "revealed", commitOK: true, pubN: v.pub_n,
      code: await sasFor(v.pub_n, v.nonce_n, apKeys.pub, apKeys.nonce),
      label: await openLabel(v.label, apKeys.priv) });
    $("approve-card-go").focus();
  }
  // Keep watching while comparing, so a withdrawn request doesn't linger.
  if (["revealing", "comparing"].includes(ap.phase)) apTimer = setTimeout(tickApprover, AP_POLL_MS);
}

async function approveNow() {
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
  $("approve-card-no").focus();
}

// The second button: "Not me" / "Cancel" / "Don't approve" decline; the
// closing states' "Done"/"Dismiss" just put the card away.
function approverSecondary() {
  const id = ap.phase === "idle" ? apPending && apPending.id : ap.id;
  if (["idle", "contributing", "revealing", "comparing"].includes(ap.phase)) {
    if (id) approvalAPI("/api/approvals/" + encodeURIComponent(id), "DELETE");
    apPending = null;
    apSet({ type: "declined" });
    $("approve-card-no").focus();
    return;
  }
  ap = { phase: "idle" };
  apPending = null;
  paintApprover();
  $("account-menu-btn").focus();
  scheduleInbox(AP_POLL_MS);
}

function stopApprovals() {
  clearTimeout(apTimer);
  clearTimeout(apInboxTimer);
  ap = { phase: "idle" };
  apKeys = null;
  apPending = null;
  stopNewDevice();
  $("approve-card").classList.add("hidden");
  paintNewDevice();
}

// ---- sign-in options (issue #1098) ----------------------------------------------

// The ceremony-proof pocket. Removing or adding a sign-in method needs a
// FRESH proof (the server holds them to a 5-minute window — stateless.go's
// ceremonyWindow); every ceremony that mints one drops it here, and
// freshProof answers only while a client-side mirror of that window still
// has margin, so a call never leaves with a proof that will be refused on
// arrival. The pocket mirrors into sessionStorage — same tab, like the
// round-trip markers — because adding Apple or an OIDC provider IS a
// full-page navigation: without the mirror, every return leg came back to
// an empty pocket and the next change re-demanded a ceremony inside the
// same 5-minute window. Sign-out drops it (proofs are per-person).
const PROOF_TTL_MS = 5 * 60 * 1000;
const PROOF_MARGIN_MS = 10 * 1000;
let ceremonyProof = null; // { proof, expires } | null
function noteProof(proof, expires) {
  if (!proof) return;
  ceremonyProof = { proof, expires: expires || Date.now() + PROOF_TTL_MS };
  try { sessionStorage.setItem("home_proof", JSON.stringify(ceremonyProof)); } catch { /* memory still holds it */ }
}
function dropProof() {
  ceremonyProof = null;
  try { sessionStorage.removeItem("home_proof"); } catch { /* nothing stored */ }
}
// 🤖 freshProofFor: the proof only when it has at least `ms` left — the
// phrase card checks before it opens, so making a phrase never outlives it.
function freshProofFor(ms) {
  const p = freshProof();
  return p && ceremonyProof.expires - ms > Date.now() ? p : null;
}
function freshProof() {
  if (!ceremonyProof) {
    try { ceremonyProof = JSON.parse(sessionStorage.getItem("home_proof") || "null"); } catch { /* mangled — an empty pocket */ }
  }
  return ceremonyProof && ceremonyProof.expires - PROOF_MARGIN_MS > Date.now()
    ? ceremonyProof.proof : null;
}

// The kind vocabulary, generalized: every sign-in method the product knows,
// in listing order. A linked kind's ADD lives in each of its rows' kebab (a
// plain "Add another" — the row already names the kind); a kind with ZERO
// linked entries gets a big first-add button below the list instead. Future
// doors (google/microsoft) slot in here — same shape, gated by their DOORS
// flag — with no restructuring.
const METHOD_KINDS = [
  { kind: "passkey", name: "Passkey", first: "Add a passkey",
    enabled: () => !!window.PublicKeyCredential, start: (e) => startAddPasskey(e) },
  { kind: "siwa", name: "Apple", first: "Add Apple",
    enabled: () => DOORS.apple, start: (e) => startAddApple(e) },
  { kind: "github", name: "GitHub", first: "Add GitHub",
    enabled: () => DOORS.github, start: (e) => startAddOidc("github", e) },
  { kind: "microsoft", name: "Microsoft", first: "Add Microsoft",
    enabled: () => DOORS.microsoft, start: (e) => startAddOidc("microsoft", e) },
  { kind: "google", name: "Google", first: "Add Google",
    enabled: () => DOORS.google, start: (e) => startAddGoogle(e) },
  { kind: "email", name: "Email", first: "Add email",
    enabled: () => DOORS.email, start: (e) => startAddEmail(e) },
];

// The step family is SERIAL card screens — one at a time, each with a back:
// the list, the confirm beat, add-email, add-passkey. (Add-Apple's "step" is
// the Apple journey itself.) showMethodsScreen swaps within the family;
// callers manage focus.
const METHOD_SCREENS = ["methods", "methods-confirm", "methods-email", "methods-passkey", "methods-combine"];
function showMethodsScreen(id) {
  closeRowMenu(false);
  for (const s of METHOD_SCREENS) $(s).classList.toggle("hidden", s !== id);
}

function methodsStatus(msg, kind) {
  const el = $("methods-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
function confirmStatus(msg, kind) {
  const el = $("methods-confirm-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
function emailStepStatus(msg, kind) {
  const el = $("methods-email-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
function passkeyStepStatus(msg, kind) {
  const el = $("methods-passkey-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// anchors is the last-fetched listing (GET /api/anchors) — renderMethods'
// input, and what the confirm step consults to pick a ceremony this account
// can actually run. armedRemove holds the row currently in its inline
// are-you-sure state, so re-renders keep it armed.
let anchors = null;
let armedRemove = "";
// livePasskeys is the account's passkey credential ids (null = not known
// yet) — what unlockCount needs to ignore a removed passkey's leftover wrap.
// Kept fresh by every anchors listing, and fetched quietly when the list
// opens so the sole-unlock guards are right without visiting Sign-in options.
let livePasskeys = null;
function noteAnchors(list) {
  livePasskeys = (list || []).filter((x) => x.kind === "passkey").map((x) => x.id);
}
async function refreshLivePasskeys() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    noteAnchors(r.anchors);
  } catch { /* unknown stays unknown — the guards count every entry */ }
}
// pendingIntent is the change the confirm step interrupted, AS DATA — the one
// continuation system behind every confirm path. In-page ceremonies resume it
// from memory (payloads intact); the confirm-with-Apple round trip carries
// its intentToken through sessionStorage and the return leg resumes the same
// way. Shapes: { kind: "add-email" | "add-passkey" | "add-apple" }, { kind:
// "verify-email", email, code } (memory-only payload), { kind: "remove",
// anchorKind, id, armed }.
let pendingIntent = null;

// intentToken / parseIntentToken serialize a pending intent for the Apple
// confirmation's full-page round trip (sessionStorage, set-or-cleared per
// trip like the other markers). Only the change's IDENTITY rides — never a
// payload: a typed address/code stays in memory, so "verify-email" degrades
// to reopening the add-email step (the same mailed code can be retyped
// there), and a removal's passed are-you-sure is deliberately dropped (a
// reloaded page re-arms rather than auto-deleting). Anchor ids are
// base64url/hex, so ":" can't ambiguate the remove form.
function intentToken(intent) {
  if (!intent) return "";
  if (intent.kind === "remove") return "remove:" + intent.anchorKind + ":" + intent.id;
  if (intent.kind === "verify-email") return "add-email";
  if (intent.kind === "combine-finish") return ""; // the combine context is memory-only
  // 🤖 phrase intents carry where they started (only the kind + origin ride).
  if (/-phrase$/.test(intent.kind)) return intent.kind + ":" + (intent.from || "devices");
  return intent.kind; // add-email | add-passkey | add-apple
}
function parseIntentToken(s) {
  if (["add-email", "add-passkey", "add-apple", "add-google", "add-microsoft", "add-github"].includes(s)) return { kind: s };
  const ph = /^(add|replace|make|remove)-phrase:(devices|vault|methods)$/.exec(s || "");
  if (ph) return ph[1] === "remove" ? { kind: "remove-phrase", from: ph[2], armed: false } : { kind: ph[1] + "-phrase", from: ph[2] };
  const m = /^remove:([^:]+):(.+)$/.exec(s || "");
  return m ? { kind: "remove", anchorKind: m[1], id: m[2] } : null;
}

// runIntent performs a parked change once a fresh proof is in hand. Callers
// guarantee the pocket is fresh; the intent decides its own navigation.
function runIntent(intent, proof) {
  switch (intent.kind) {
    case "add-email": openMethodsEmailStep(); return;
    case "add-passkey": openMethodsPasskeyStep(); return;
    case "add-apple": startAddApple(null); return; // pocket is fresh — straight to Apple in link mode
    case "add-google": startAddOidc("google", null); return;
    case "add-microsoft": startAddOidc("microsoft", null); return;
    case "add-github": startAddOidc("github", null); return;
    // 🤖 phrase sign-in: the card opens (or, after a reload, the removal
    // re-arms rather than auto-deleting — the anchors rule).
    case "add-phrase": case "replace-phrase": case "make-phrase":
      phraseMakeFrom = intent.from || "devices";
      if (!canMakePhrase()) { for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden"); openDevices(); return; }
      openPhraseMake(intent.kind.replace("-phrase", ""));
      return;
    case "remove-phrase":
      for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden");
      openDevices();
      if (!canMakePhrase()) return;
      if (intent.armed === false) { armedPhraseRemove = true; renderPhraseGroup(); focusPhraseRow(); return; }
      doRemovePhrase(proof);
      return;
    case "verify-email":
      // In-memory only (never serialized): retry the exact typed code — it
      // survived, link mode gates on the proof BEFORE redeeming (email.go).
      backToMethodsList("", "", { reload: false });
      finishEmailAdd(intent.email, intent.code, proof);
      return;
    case "combine-finish":
      // In-memory only: the survivor's proof lapsed mid-combine; finish now.
      combineFinish(intent.movedSpaces || 0);
      return;
    case "remove": {
      const a = (anchors || []).find((x) => x.kind === intent.anchorKind && x.id === intent.id);
      backToMethodsList("", "", { reload: !a }); // row gone meanwhile → just the fresh list
      if (!a) return;
      if (intent.armed) {
        // The are-you-sure was passed right before an in-page confirm —
        // complete the removal.
        doRemoveAnchor(a, proof);
      } else {
        // The Apple round trip reloaded the page: the destructive tap stays
        // explicit — re-arm THAT row's are-you-sure instead of auto-deleting.
        armedRemove = intent.anchorKind + "/" + intent.id;
        renderMethods();
        focusMethodRow(armedRemove, "button.danger-ink");
      }
      return;
    }
  }
}

async function openMethods() {
  hideVault();
  resetMethodsSteps();
  armedRemove = "";
  pendingIntent = null;
  methodsStatus("");
  showMethodsScreen("methods");
  $("methods-title").focus(); // announce the step; rows load in beneath
  await loadAnchors();
}

function closeMethods() {
  resetMethodsSteps();
  pendingIntent = null;
  combine = null; // abandoning the flow touches neither account
  for (const s of METHOD_SCREENS) $(s).classList.add("hidden");
  // Back to whichever signed-in view this session actually has — anchor-born
  // sessions may still be sealed (no vault object to render).
  if (vault) showVault(); else showSealedVault();
}

// backToMethodsList returns from a sub-step (or finishes a flow) to the
// list, with the outcome line where the person lands.
function backToMethodsList(msg, kind, { reload = true } = {}) {
  showMethodsScreen("methods");
  $("methods-title").focus();
  methodsStatus(msg || "", kind);
  if (reload) loadAnchors();
}

// resetMethodsSteps parks every sub-step — shared by open/close/sign-out so
// no half-finished round trip greets the next visit.
function resetMethodsSteps() {
  // The confirm step.
  $("methods-confirm-phrase").classList.add("hidden");
  $("methods-cphrase").classList.add("hidden");
  $("methods-confirm-passkey").classList.add("hidden");
  $("methods-confirm-apple").classList.add("hidden");
  $("methods-confirm-google").classList.add("hidden");
  $("methods-confirm-microsoft").classList.add("hidden");
  $("methods-confirm-github").classList.add("hidden");
  $("methods-confirm-email").classList.add("hidden");
  $("methods-cemail").classList.add("hidden");
  $("methods-cemail-form").classList.remove("hidden");
  $("methods-cemail-code-form").classList.add("hidden");
  $("methods-cemail-addr").value = "";
  $("methods-cemail-code").value = "";
  confirmStatus("");
  // The add-email step.
  $("methods-email-form").classList.remove("hidden");
  $("methods-email-code-form").classList.add("hidden");
  $("methods-email-addr").value = "";
  $("methods-email-code").value = "";
  emailStepStatus("");
  // The add-passkey step.
  passkeyAddBegin = null;
  passkeyStepStatus("");
  // The combine step's stages + the 409 offer (the combine CONTEXT itself
  // survives — only closing the family or finishing clears it).
  $("combine-offer").classList.add("hidden");
  $("combine-prove").classList.add("hidden");
  $("combine-code").classList.add("hidden");
  $("combine-apple-go").classList.add("hidden");
  $("combine-oidc-go").classList.add("hidden");
  $("combine-code-input").value = "";
  $("combine-vault").classList.add("hidden");
  $("combine-unlock").classList.add("hidden");
  $("combine-skip").classList.add("hidden");
  $("combine-skip-confirm").classList.add("hidden");
  combineStatus("");
}

async function loadAnchors() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    anchors = r.anchors || [];
    noteAnchors(anchors);
    renderMethods();
  } catch (e) {
    methodsStatus(e.message || "Couldn't load your sign-in options — try again.", "error");
  }
}

// methodAdded is the row's quiet second line — "added 12 Jul", year only
// when it isn't this year's.
function methodAdded(ts) {
  if (!ts) return "";
  const d = new Date(ts * 1000);
  const opts = { day: "numeric", month: "short" };
  if (d.getFullYear() !== new Date().getFullYear()) opts.year = "numeric";
  return "added " + d.toLocaleDateString(undefined, opts);
}

// ---- method labels --------------------------------------------------------------

// A method row's human label ("personal", the email address) is E2EE state,
// never server metadata: vault.obj.methods = { "<kind>/<id>": { label } },
// keyed the way the anchors listing names rows, riding the sealed blob like
// space names do. Sealed sessions (no DEK) neither show nor offer labels.
let editingLabel = "";

function canLabel() { return !!(vault && dekKey); }

function methodLabel(key) {
  const m = vault && vault.obj && vault.obj.methods;
  return (m && m[key] && m[key].label) || "";
}

async function setMethodLabel(key, label) {
  if (!canLabel()) return;
  const m = { ...(vault.obj.methods || {}) };
  if (label) m[key] = { label }; else delete m[key];
  if (Object.keys(m).length) vault.obj.methods = m; else delete vault.obj.methods;
  await saveVault();
}

// labelNewEmail stores a just-verified address as its anchor's label. The
// client can't compute the anchor id (that's the server's peppered blind
// index), so diff the listing: the email id that wasn't there before the
// add is the one just created.
async function labelNewEmail(email) {
  if (!canLabel()) return;
  const before = new Set((anchors || []).filter((x) => x.kind === "email").map((x) => x.id));
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    const fresh = (r.anchors || []).filter((x) => x.kind === "email" && !before.has(x.id));
    if (fresh.length === 1) { await setMethodLabel("email/" + fresh[0].id, email); renderMethods(); }
  } catch { /* the label is a nicety — the anchor itself is already in */ }
}

function renderMethods() {
  closeRowMenu(false);
  const box = $("methods-list");
  box.textContent = "";
  if (anchors && anchors.length) {
    const ul = document.createElement("ul");
    ul.className = "methods";
    // 🤖 The phrase is managed in Ways to unlock (decision 7 keeps the two
    // lists apart) — its removal must re-seal the vault.
    for (const a of anchors) if (a.kind !== "phrase") ul.append(methodRow(a));
    box.append(ul);
  } else if (anchors) {
    // Can't normally happen (a signed-in account always has a way in) — a
    // racing removal from another device can strand a beat, though.
    box.append(emptyLine("No sign-in methods to show."));
  }
  renderMethodsAdd();
}

// renderMethodsAdd builds the big first-add buttons: one per LIVE kind with
// zero linked entries (a linked kind's add lives in its rows' kebab).
function renderMethodsAdd() {
  const box = $("methods-add");
  box.textContent = "";
  for (const k of METHOD_KINDS) {
    if (!k.enabled()) continue;
    if ((anchors || []).some((a) => a.kind === k.kind)) continue;
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "secondary";
    btn.textContent = k.first;
    const glyph = kindGlyph(k.kind);
    if (glyph) btn.prepend(glyph);
    btn.addEventListener("click", (e) => k.start(e));
    box.append(btn);
  }
}

// The same three dots as the account kebab (static, in-code SVG).
const KEBAB_SVG =
  '<svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true" fill="currentColor">' +
  '<circle cx="8" cy="3" r="1.5"/><circle cx="8" cy="8" r="1.5"/><circle cx="8" cy="13" r="1.5"/></svg>';

function methodRow(a) {
  const li = document.createElement("li");
  const key = a.kind + "/" + a.id;
  li.dataset.key = key;
  const def = METHOD_KINDS.find((k) => k.kind === a.kind);
  const label = def ? def.name : a.kind;
  const tag = methodLabel(key); // "" when unlabelled, or the vault is sealed
  const added = methodAdded(a.created_at);
  // A labelled row leads with the label — the distinguisher earns the bold
  // ("1Password Eleven key" over "Passkey · added 3 Jul"); unlabelled rows
  // keep the kind on top. The aria name reads in the same order.
  const longName = (tag ? tag + ", " + label : label) + (added ? ", " + added : "");

  const main = document.createElement("div");
  main.className = "method-main";
  const name = document.createElement("span");
  name.className = "method-name";
  name.textContent = tag || label;
  main.append(name);
  if (editingLabel === key) {
    main.append(labelEditor(key, tag, longName));
  } else {
    const subText = (tag ? [label, added] : [added]).filter(Boolean).join(" · ");
    if (subText) {
      const sub = document.createElement("span");
      sub.className = "method-added";
      sub.textContent = subText;
      main.append(sub);
    }
  }
  li.append(main);

  if (armedRemove === key) {
    // The inline are-you-sure beat (never a browser confirm()): the row's
    // own controls become the question.
    const yes = document.createElement("button");
    yes.type = "button";
    yes.className = "pill danger-ink";
    yes.textContent = "Remove";
    yes.setAttribute("aria-label", "Yes, remove " + longName);
    yes.addEventListener("click", () => {
      armedRemove = "";
      renderMethods(); // disarm before the (async) removal repaints
      focusMethodRow(key, "button"); // keep focus off <body> mid-flight
      performRemove(a);
    });
    const no = document.createElement("button");
    no.type = "button";
    no.className = "pill";
    no.textContent = "Keep";
    no.setAttribute("aria-label", "Keep " + longName);
    no.addEventListener("click", () => {
      armedRemove = "";
      renderMethods();
      focusMethodRow(key, "button");
    });
    li.append(yes, no);
  } else if (editingLabel !== key) {
    li.append(rowKebab(key, def, longName, a));
  }
  return li;
}

// The inline label editor (never a browser prompt): the row's sub-line
// becomes a small form. Enter saves, Escape or Cancel keeps the old label.
function labelEditor(key, current, longName) {
  const form = document.createElement("form");
  form.className = "label-edit";
  const input = document.createElement("input");
  input.type = "text";
  input.maxLength = 60;
  input.value = current;
  input.placeholder = "e.g. personal, work";
  input.setAttribute("aria-label", "Label for " + longName);
  const save = document.createElement("button");
  save.type = "submit";
  save.className = "pill";
  save.textContent = "Save";
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "pill";
  cancel.textContent = "Cancel";
  cancel.setAttribute("aria-label", "Cancel editing the label for " + longName);
  const done = () => { editingLabel = ""; renderMethods(); focusMethodRow(key, ".icon-kebab"); };
  form.addEventListener("submit", async (e) => {
    e.preventDefault();
    save.disabled = cancel.disabled = true;
    try {
      await setMethodLabel(key, input.value.trim());
      done();
    } catch {
      save.disabled = cancel.disabled = false;
      methodsStatus("Couldn’t save the label — try again.", "error");
    }
  });
  cancel.addEventListener("click", done);
  input.addEventListener("keydown", (e) => { if (e.key === "Escape") { e.stopPropagation(); done(); } });
  form.append(input, save, cancel);
  return form;
}

// rowKebab is the row's own menu — the account kebab's vocabulary scaled
// down: aria-haspopup/expanded, focus onto the first item, Escape and
// outside-click both close (the shared manager keeps one open at a time).
// It holds "Add another" (when the kind's door is live) and Remove.
function rowKebab(key, def, longName, a) {
  const wrap = document.createElement("div");
  wrap.className = "row-kebab-wrap";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "icon-kebab";
  btn.setAttribute("aria-haspopup", "menu");
  btn.setAttribute("aria-expanded", "false");
  btn.setAttribute("aria-label", "Options for " + longName);
  btn.innerHTML = KEBAB_SVG;
  const menu = document.createElement("div");
  menu.className = "menu-pop hidden";
  menu.setAttribute("role", "menu");
  menu.setAttribute("aria-label", "Options for " + longName);
  if (def && def.enabled()) {
    const add = document.createElement("button");
    add.type = "button";
    add.setAttribute("role", "menuitem");
    // Visibly just "Add another" — the row names the kind. The accessible
    // name carries it for menus read out of visual context ("Add another
    // Passkey"); label-in-name holds, the visible text is its prefix.
    add.textContent = "Add another";
    add.setAttribute("aria-label", "Add another " + (def.name || a.kind));
    add.addEventListener("click", (e) => { closeRowMenu(false); def.start(e); });
    menu.append(add);
  }
  if (canLabel()) {
    const lab = document.createElement("button");
    lab.type = "button";
    lab.setAttribute("role", "menuitem");
    lab.textContent = methodLabel(key) ? "Edit label" : "Add a label";
    lab.setAttribute("aria-label", (methodLabel(key) ? "Edit the label for " : "Add a label for ") + longName);
    lab.addEventListener("click", () => {
      closeRowMenu(false);
      editingLabel = key;
      armedRemove = "";
      renderMethods();
      focusMethodRow(key, "input");
    });
    menu.append(lab);
  }
  const rm = document.createElement("button");
  rm.type = "button";
  rm.setAttribute("role", "menuitem");
  rm.className = "danger-ink";
  rm.textContent = "Remove";
  rm.setAttribute("aria-label", "Remove " + longName);
  rm.addEventListener("click", () => {
    closeRowMenu(false);
    armedRemove = key;
    editingLabel = "";
    renderMethods();
    focusMethodRow(key, "button.danger-ink"); // the are-you-sure's Remove
  });
  menu.append(rm);
  btn.addEventListener("pointerdown", () => { rowMenuPointerOpen = true; });
  btn.addEventListener("click", () => toggleRowMenu(btn, menu));
  wrap.append(btn, menu);
  return wrap;
}

// One row menu open at a time, with the account menu's open/close manners
// (including its pointer-open focus-ring courtesy).
let openRowMenuState = null; // { btn, menu } | null
let rowMenuPointerOpen = false;
function toggleRowMenu(btn, menu) {
  if (openRowMenuState && openRowMenuState.menu === menu) { closeRowMenu(true); return; }
  closeRowMenu(false);
  menu.classList.toggle("pointer-open", rowMenuPointerOpen);
  rowMenuPointerOpen = false;
  menu.classList.remove("hidden");
  btn.setAttribute("aria-expanded", "true");
  openRowMenuState = { btn, menu };
  menu.querySelector('[role="menuitem"]').focus();
  addEventListener("pointerdown", rowMenuOutside, true);
  addEventListener("keydown", rowMenuKey, true);
}
function closeRowMenu(refocus) {
  if (!openRowMenuState) return;
  openRowMenuState.menu.classList.add("hidden");
  openRowMenuState.btn.setAttribute("aria-expanded", "false");
  if (refocus) openRowMenuState.btn.focus();
  openRowMenuState = null;
  removeEventListener("pointerdown", rowMenuOutside, true);
  removeEventListener("keydown", rowMenuKey, true);
}
function rowMenuOutside(e) {
  if (!e.target.closest || !e.target.closest(".row-kebab-wrap")) closeRowMenu(false);
}
function rowMenuKey(e) {
  if (e.key === "Escape") { e.preventDefault(); closeRowMenu(true); }
}

// focusMethodRow puts focus back where a re-render dropped it.
function focusMethodRow(key, selector) {
  for (const li of $("methods-list").querySelectorAll("li")) {
    if (li.dataset.key === key) { li.querySelector(selector)?.focus(); return; }
  }
}

// performRemove: a fresh proof first — SERIALLY, via the confirm step when
// the pocket is empty (list → confirm → back to the list → the DELETE) —
// then doRemoveAnchor. The server's refusals — notably the last-method 409
// ("that's the last way into this account…") — show inline, verbatim.
function performRemove(a) {
  const p = freshProof();
  if (p) { doRemoveAnchor(a, p); return; }
  // armed: the are-you-sure was just passed, so an in-page confirm completes
  // the removal; the round-trip serialization drops the flag on purpose.
  pendingIntent = { kind: "remove", anchorKind: a.kind, id: a.id, armed: true };
  openMethodsConfirmStep();
}

async function doRemoveAnchor(a, proof) {
  methodsStatus("Removing…", "busy");
  try {
    if (a.kind === "passkey" && await passkeyIsLastUnlock(a.id)) {
      methodsStatus("That passkey is the only thing that can open your saved spaces. Add another way to unlock in Your devices first, then remove it.", "error");
      armedRemove = "";
      renderMethods();
      return;
    }
    await apiJSON("/api/anchors/" + encodeURIComponent(a.kind) + "/" + encodeURIComponent(a.id), {
      method: "DELETE",
      headers: { "X-Ceremony-Proof": proof },
    });
    methodsStatus("Removed.", "ok");
    // The wrap goes FIRST, awaited: the label save below seals this tab's
    // copy of the keys map, so it must already be the post-removal one or
    // it would write the dead wrap straight back.
    if (a.kind === "passkey") await dropPasskeyWrap(a.id);
    setMethodLabel(a.kind + "/" + a.id, "").catch(() => { /* orphaned label — harmless */ });
  } catch (e) {
    methodsStatus((e && e.message) || "Couldn't remove it.", "error");
  }
  await loadAnchors(); // either way — a refusal means the list needs truth
  // The focused row may just have vanished — never strand focus on <body>.
  if (document.activeElement === document.body) $("methods-title").focus();
}

// passkeyIsLastUnlock: would removing this passkey leave the saved list with
// nothing that can open it? The server only refuses removing the last way to
// SIGN IN; an account can sign in with Apple or email and still have its
// spaces locked under this one passkey (no browser key yet, or a removed
// device). Reads the header from the server when this tab is sealed — the
// keys map is cleartext, so no DEK is needed to count.
async function passkeyIsLastUnlock(id) {
  let keys = vault && vault.keys;
  if (!keys) {
    const got = await fetchBlob(state.token);
    if (!got) return false; // nothing saved, nothing to strand
    keys = unpackBlob(got.bytes).keys;
  }
  return strandsVault(keys, id, livePasskeys);
}

// dropPasskeyWrap removes a just-deleted passkey's wrap from the saved list —
// both this tab's copy (an account that has never saved anything has ONLY
// that copy, and its first save would write the dead wrap out) and the
// stored header (header-only, no DEK, so it works from a sealed tab). Best
// effort: a leftover wrap is inert, and the guards ignore it once the
// listing has refreshed.
async function dropPasskeyWrap(id) {
  if (vault && vault.keys && id in vault.keys && Object.keys(vault.keys).length > 1) {
    const next = { ...vault.keys };
    delete next[id];
    vault.keys = next;
  }
  try {
    const r = await removeKeyEntry(state.token, id);
    if (r && vault) { vault.keys = r.keys; vault.version = r.version; }
  } catch { /* inert leftover; livePasskeys already discounts it */ }
}

function resumeIntent() {
  const intent = pendingIntent;
  pendingIntent = null;
  const p = freshProof();
  if (intent && p) runIntent(intent, p);
}

// ---- the confirm step -----------------------------------------------------------

// The confirm rungs, in fallback order; last-used (the #1112 marker) is
// promoted to the front. Each rung answers "can this account actually run
// it" from the anchors listing — the server takes a fresh proof from ANY
// door equally (stateless.go's ceremonyUser), so the step offers every one
// the account has, never passkey-or-bust. Apple doubles as the fallback for
// an account whose listing hasn't loaded (the pre-anchors shape).
const CONFIRM_RUNGS = ["passkey", "apple", "google", "microsoft", "github", "email", "phrase"];
function confirmRungAvailable(rung) {
  if (rung === "phrase") return accountHasPhrase(); // 🤖 a phrase-only account's one rung
  const kinds = new Set((anchors || []).map((x) => x.kind));
  if (rung === "passkey") return !!window.PublicKeyCredential && kinds.has("passkey");
  if (rung === "apple") return DOORS.apple && kinds.has("siwa");
  // google | microsoft | github | email — anchor kinds verbatim, gated by the
  // door being LIVE on this build (a dark door can't run its ceremony).
  return DOORS[rung] && kinds.has(rung);
}

// openMethodsConfirmStep is the serial "it's really you" screen, FIRST
// whenever an action needs a proof the pocket doesn't hold. Every door the
// account has shows, last-used first; the email rung unfolds into its code
// mini-form (immediately when it's the only rung — no pointless extra tap).
function openMethodsConfirmStep(note) {
  resetMethodsSteps(); // fresh forms; the parked change rides pendingIntent
  showMethodsScreen("methods-confirm");
  let rungs = CONFIRM_RUNGS.filter(confirmRungAvailable);
  if (!rungs.length) rungs = ["apple"];
  let last = "";
  try { last = localStorage.getItem("home_last_signin") || ""; } catch { /* fallback order stands */ }
  if (rungs.includes(last)) rungs = [last, ...rungs.filter((r) => r !== last)];
  const btns = {
    passkey: $("methods-confirm-passkey"), apple: $("methods-confirm-apple"),
    google: $("methods-confirm-google"), microsoft: $("methods-confirm-microsoft"),
    github: $("methods-confirm-github"), email: $("methods-confirm-email"),
    phrase: $("methods-confirm-phrase"),
  };
  for (const [rung, btn] of Object.entries(btns)) btn.classList.toggle("hidden", !rungs.includes(rung));
  // DOM order is focus order — append MOVES the wired nodes into rung order.
  for (const rung of rungs) $("methods-confirm-actions").append(btns[rung]);
  const why = $("methods-confirm-why");
  if (note) confirmStatus(note, "error");
  if (rungs.length === 1 && rungs[0] === "phrase") {
    // 🤖 The one rung is the phrase: straight to its field.
    why.textContent = "Changing your sign-in options needs a quick check — confirm it's you and you'll carry straight on.";
    openConfirmPhrase();
  } else if (rungs.length === 1 && rungs[0] === "email") {
    btns.email.classList.add("hidden"); // the one rung — straight to its form
    why.textContent = "Changing your sign-in options needs a quick check — enter the email address you sign in with and we'll send a code.";
    $("methods-cemail").classList.remove("hidden");
    $("methods-cemail-addr").focus();
  } else {
    why.textContent = rungs.length === 1
      ? "Changing your sign-in options needs a quick check — confirm it's you and you'll carry straight on."
      : "Changing your sign-in options needs a quick check — confirm it's you with any of these and you'll carry straight on.";
    btns[rungs[0]].focus();
  }
}

// The email rung's tap unfolds the code mini-form in place — the other
// rungs stay, so a mind-change needs no back-and-forth.
function confirmMethodsEmail() {
  $("methods-confirm-email").classList.add("hidden");
  $("methods-cemail").classList.remove("hidden");
  $("methods-cemail-addr").focus();
}

async function confirmMethodsPasskey() {
  const btn = $("methods-confirm-passkey");
  btn.disabled = true;
  confirmStatus("Confirming it’s you…", "busy");
  try {
    // Only the proof is kept — this tab's session stays as it is (picking a
    // different account's passkey just makes the follow-on call miss, said
    // inline on the list).
    const { proof } = await runLogin(loginBegin);
    noteProof(proof);
    resumeIntent();
  } catch (e) {
    confirmStatus(friendlyCeremonyError(e, "signin").message, "error");
  } finally {
    prefetchLogin(); // ceremony options are single-use — ready the next
    btn.disabled = false;
  }
}

function confirmMethodsApple(e) {
  // A fresh Apple sign-in mints the proof (finishSiwa pockets it); the
  // markers route the return leg straight back into the flow: methodsReturn
  // lands on the step family, and the serialized intent RESUMES the parked
  // change (the add step opens, a removal re-arms) instead of the bare list.
  const intent = intentToken(pendingIntent);
  pendingIntent = null; // payloads can't survive the navigation; the token rides
  startAppleSignIn(e, { methodsReturn: true, intent });
}

// confirmMethodsOidc — the Apple confirm through an OIDC web door: the same
// marker-routed round trip (finishOidc pockets the proof, methodsReturn
// lands back on the step family, the intent resumes). select_account so a
// person with several provider accounts can pick the linked one.
function confirmMethodsOidc(provider, e) {
  const intent = intentToken(pendingIntent);
  pendingIntent = null; // payloads can't survive the navigation; the token rides
  startOidcSignIn(provider, e, { methodsReturn: true, intent, select: true });
}

// The confirm step's email re-verify: the same two-step form as the door,
// but the answer's TOKEN is deliberately dropped — the proof is the point,
// and this tab keeps the session it already has.
async function cemailSend(e) {
  e.preventDefault();
  const email = $("methods-cemail-addr").value.trim();
  const btn = $("methods-cemail-send");
  btn.disabled = true;
  btn.classList.add("loading");
  confirmStatus("Sending your code…", "busy");
  const spinFloor = new Promise((r) => setTimeout(r, 900)); // same floor as the door
  try {
    await Promise.all([apiJSON("/api/email/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email }),
    }), spinFloor]);
    confirmStatus("Check your email for a 6-digit code.", "");
    $("methods-cemail-form").classList.add("hidden");
    $("methods-cemail-code-form").classList.remove("hidden");
    $("methods-cemail-code").focus();
  } catch (err) {
    confirmStatus(err.message || "Couldn’t send the code — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

async function cemailVerify(e) {
  e.preventDefault();
  const email = $("methods-cemail-addr").value.trim();
  const code = $("methods-cemail-code").value.trim();
  const btn = $("methods-cemail-verify");
  btn.disabled = true;
  btn.classList.add("loading");
  confirmStatus("Checking your code…", "busy");
  try {
    const res = await apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email, code }),
    });
    noteProof(res.proof);
    resumeIntent();
  } catch (err) {
    confirmStatus(err.message || "That code didn’t work — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

// ---- the add steps --------------------------------------------------------------

// startAddApple begins the ADD-APPLE round trip: a fresh proof first —
// serially, via the confirm step when needed — then the ordinary Apple
// hand-off with the link marker, so the #siwa= return posts link:true
// instead of signing in (the proof rides sessionStorage beside the state;
// the server holds it to the same 5-minute window).
function startAddApple(e) {
  const src = e && e.currentTarget;
  const go = (proof) => startAppleSignIn(
    // The pressed button spins when it's still on screen (the big first-add
    // button); a menu-born add has no visible button left, so a detached one
    // absorbs the spinner and the smoke cover carries the wait.
    { currentTarget: src && src.isConnected ? src : document.createElement("button") },
    { linkProof: { proof, expires: ceremonyProof ? ceremonyProof.expires : Date.now() + PROOF_TTL_MS } });
  const p = freshProof();
  if (p) { go(p); return; }
  pendingIntent = { kind: "add-apple" };
  openMethodsConfirmStep();
}

// startAddOidc — the ADD round trip through any OIDC web door.
function startAddOidc(provider, e) {
  const src = e && e.currentTarget;
  const go = (proof) => startOidcSignIn(provider,
    { currentTarget: src && src.isConnected ? src : document.createElement("button") },
    { select: true, linkProof: { proof, expires: ceremonyProof ? ceremonyProof.expires : Date.now() + PROOF_TTL_MS } });
  const p = freshProof();
  if (p) { go(p); return; }
  pendingIntent = { kind: "add-" + provider };
  openMethodsConfirmStep();
}
function startAddGoogle(e) { startAddOidc("google", e); }

// startAddEmail / startAddPasskey open their serial card steps — confirm
// first when the pocket is empty (list → confirm → the add step → list).
function startAddEmail() {
  if (freshProof()) { openMethodsEmailStep(); return; }
  pendingIntent = { kind: "add-email" };
  openMethodsConfirmStep();
}
function startAddPasskey() {
  if (freshProof()) { openMethodsPasskeyStep(); return; }
  pendingIntent = { kind: "add-passkey" };
  openMethodsConfirmStep();
}

function openMethodsEmailStep() {
  resetMethodsSteps();
  showMethodsScreen("methods-email");
  $("methods-email-addr").focus();
}

async function methodsEmailSend(e) {
  e.preventDefault();
  const email = $("methods-email-addr").value.trim();
  const btn = $("methods-email-send");
  btn.disabled = true;
  btn.classList.add("loading");
  emailStepStatus("Sending your code…", "busy");
  const spinFloor = new Promise((r) => setTimeout(r, 900));
  try {
    await Promise.all([apiJSON("/api/email/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email }),
    }), spinFloor]);
    emailStepStatus("Check your email for a 6-digit code.", "");
    $("methods-email-form").classList.add("hidden");
    $("methods-email-code-form").classList.remove("hidden");
    $("methods-email-code").focus();
  } catch (err) {
    emailStepStatus(err.message || "Couldn’t send the code — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

async function methodsEmailVerify(e) {
  e.preventDefault();
  const email = $("methods-email-addr").value.trim();
  const code = $("methods-email-code").value.trim();
  const proof = freshProof();
  if (!proof) {
    // The proof lapsed while the code round-tripped. The code survives —
    // link mode gates on the proof BEFORE redeeming (email.go) — so run the
    // confirm step again, then retry this exact verify.
    pendingIntent = { kind: "verify-email", email, code };
    openMethodsConfirmStep("That took a little while — confirm it’s you again.");
    return;
  }
  const btn = $("methods-email-verify");
  btn.disabled = true;
  btn.classList.add("loading");
  emailStepStatus("Checking your code…", "busy");
  try {
    await finishEmailAdd(email, code, proof);
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

// finishEmailAdd posts the link verify and lands the outcome: success goes
// back to the list with the good news; a refusal shows wherever the person
// is (the add step, or the list after a confirm-step retry), verbatim. The
// 409 ("that address already signs in somewhere else") is the COMBINE
// doorway (#1098): the error line grows the offer that opens the combine
// step — keyed off the status, never off message text.
async function finishEmailAdd(email, code, proof) {
  const res = await fetch("/api/email/verify", {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Ceremony-Proof": proof },
    body: JSON.stringify({ email, code, link: true }),
  });
  if (res.ok) {
    labelNewEmail(email); // fire-and-forget: the address becomes the row's E2EE label
    backToMethodsList("Email added — you can sign in with it now.", "ok");
    return;
  }
  const msg = ((await res.text().catch(() => "")) || "").trim() || "That code didn’t work — try again.";
  const onEmailStep = !$("methods-email").classList.contains("hidden");
  if (onEmailStep) emailStepStatus(msg, "error"); else backToMethodsList(msg, "error");
  if (res.status === 409) {
    combine = { kind: "email", email };
    showCombineOffer(onEmailStep ? "methods-email-status" : "methods-status");
  }
}

// The add-passkey step: one button, so navigator.credentials.create fires
// inside a fresh tap (Safari drops the activation across a network await).
// The register options are fetched WITH the proof at step open — that's what
// makes the new passkey attach to THIS account instead of minting a fresh
// one (webauthn.go's register/begin).
let passkeyAddBegin = null;

// 🤖 passkeyFlavour: "signin" (Sign-in options' "Add a passkey") or
// "unlock" (Ways to unlock's "Add another way to unlock" — E's words, and
// Back returns there).
let passkeyFlavour = "signin";
function openMethodsPasskeyStep() {
  resetMethodsSteps();
  const unlock = passkeyFlavour === "unlock";
  $("methods-passkey-title").textContent = unlock ? pt("noprf.title") : "Add another passkey";
  $("methods-passkey-sub").textContent = unlock ? pt("noprf.sub")
    : "Create a passkey on this device or in your password manager — one more one-tap way into this account.";
  $("methods-passkey-create").textContent = unlock ? pt("noprf.save") : "Create the passkey";
  $("methods-passkey-back").setAttribute("aria-label", unlock ? "Back to ways to unlock" : "Back to sign-in options");
  $("methods-passkey-create").classList.remove("hidden");
  $("methods-passkey-noprf").classList.add("hidden");
  showMethodsScreen("methods-passkey");
  $("methods-passkey-create").focus();
  prefetchPasskeyAddBegin();
}

function prefetchPasskeyAddBegin() {
  const proof = freshProof();
  if (!proof) return;
  apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } })
    .then((v) => { passkeyAddBegin = v; })
    .catch(() => { passkeyAddBegin = null; });
}

async function addPasskeyCeremony() {
  const btn = $("methods-passkey-create");
  btn.disabled = true;
  passkeyStepStatus("Creating your passkey…", "busy");
  let begin = passkeyAddBegin;
  passkeyAddBegin = null; // ceremony options are single-use
  try {
    if (!begin) {
      const proof = freshProof();
      if (!proof) {
        // Sat on this step past the window — the confirm step runs again,
        // then reopens here with fresh proof-carrying options.
        pendingIntent = { kind: "add-passkey" };
        openMethodsConfirmStep("That took a little while — confirm it’s you again.");
        return;
      }
      // The prefetch missed (slow network); fetching here may cost Safari's
      // activation — the retry tap then uses the fresh prefetch below.
      begin = await apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } });
    }
    const reg = await runRegister(begin, { allowNoPrf: true });
    noteProof(reg.proof);
    if (!reg.prf) {
      // 🤖 E: kept as a way to sign in — and the phrase offered right here,
      // where the spaces are open (the register just minted a fresh proof).
      passkeyStepStatus(pt("noprf.kept"), "ok");
      $("methods-passkey-create").classList.add("hidden");
      $("methods-passkey-noprf").classList.toggle("hidden", !canMakePhrase());
      if (canMakePhrase()) $("noprf-make").focus(); else $("methods-passkey-title").focus();
      return;
    }
    // When this tab holds the DEK, wrap it for the new credential too — the
    // passkey then OPENS the list, not just signs in. A saved vault saves
    // now; 🤖 an unsaved one (a fresh account, no space yet — an empty
    // vault save would trip the creation-eligibility gate, see
    // createPasskey) carries the wrap to its first enrolment via the
    // pending stash. Sealed tabs skip it: identity-only is still a real way
    // in under the anchor model.
    if (dekKey && vault && reg.prf) {
      try {
        const kek = await kekFromPRF(reg.prf);
        vault.keys[reg.credId] = await wrapDEK(dekKey, kek);
        if (vault.version !== "0") await saveVault(); else stashPendingKeys();
      } catch { /* the passkey works for sign-in; the wrap can land later */ }
    }
    if (passkeyFlavour === "unlock") { leavePasskeyStep(); devicesStatus("Added — it opens your spaces.", "ok"); return; }
    backToMethodsList("Passkey added — one tap next time on this device.", "ok");
  } catch (e) {
    prefetchPasskeyAddBegin(); // options were spent — ready a retry
    if (e && e.message === "no-prf") {
      passkeyStepStatus("This device can’t protect your sign-in here (no PRF support) — try a different device or password manager.", "error");
    } else {
      passkeyStepStatus(formatCeremonyError(e, "create"), "error");
    }
  } finally {
    btn.disabled = false;
  }
}

// ---- combine your accounts (#1098's merge) --------------------------------------

// The in-flight combine context, memory-only: which anchor kind collided
// ("email" | "apple"), the typed address (email kind), and — once stage A
// proves the other side — the ABSORBED account's credentials. Those are
// deliberately never adopted as the session and never persisted: this tab
// stays signed into the SURVIVOR; the absorbed token+proof exist only to
// move its vault and feed absorb_proof to POST /api/account/merge
// (merge.go). Cancel anywhere just drops this object — nothing destructive
// happens before the explicit beats.
let combine = null; // { kind, email?, absorbedToken?, absorbedProof?, absorbedExpires?, absorbedBlob?, absorbedPasskeyIds? }

function combineStatus(msg, kind) {
  const el = $("combine-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// showCombineOffer grows the offer under whichever status line carries the
// 409 — the node moves beside it (like #newhere follows its surface) and
// resets hide it again.
function showCombineOffer(statusId) {
  $(statusId).insertAdjacentElement("afterend", $("combine-offer"));
  $("combine-offer").classList.remove("hidden");
}

// absorbedProofFresh mirrors freshProof for the OTHER side's proof — the
// merge and the absorbed-blob delete both refuse a stale one server-side,
// so a lapsed proof re-runs the prove stage instead of burning a call.
function absorbedProofFresh() {
  return !!(combine && combine.absorbedProof && combine.absorbedExpires - PROOF_MARGIN_MS > Date.now());
}

// openCombineStep is the serial combine screen. Stage A (prove the other
// account) when the absorbed side is still unproven; a proven side goes
// straight to stage B (its spaces). The Apple prove is a full round trip
// (merge-apple intent), so its return re-enters here already proven.
function openCombineStep() {
  if (!combine) { backToMethodsList("", "", { reload: false }); return; }
  resetMethodsSteps();
  showMethodsScreen("methods-combine");
  $("combine-title").focus();
  if (absorbedProofFresh()) { combineVaultStage(); return; }
  combine.absorbedProof = ""; // a stale proof re-proves from scratch
  $("combine-prove").classList.remove("hidden");
  if (combine.kind === "email") {
    // The add-flow's code was spent by the 409 (the redeem happens before
    // the conflict answer), so a FRESH code proves the other side — say so.
    $("combine-prove-note").textContent =
      "First, prove the other account is yours: we’re sending another code to " + combine.email + ".";
    $("combine-code").classList.remove("hidden");
    combineRequestCode();
    $("combine-code-input").focus();
  } else if (combine.kind === "apple") {
    // The button says it all (Paul: no "First, prove…" preamble); only the
    // email prove keeps its note — it names where the code went.
    $("combine-prove-note").textContent = "";
    $("combine-apple-go").classList.remove("hidden");
    $("combine-apple-go").focus();
  } else {
    // A provider kind (google/microsoft/github): one generic go button,
    // dressed per provider — brand class, display name, cloned glyph.
    const p = OIDC_WEB[combine.kind];
    $("combine-prove-note").textContent = "";
    const go = $("combine-oidc-go");
    go.className = { google: "google-btn", microsoft: "ms-btn", github: "gh-btn" }[combine.kind];
    go.textContent = "Continue with " + p.display;
    const glyph = kindGlyph(combine.kind);
    if (glyph) go.prepend(glyph);
    go.focus();
  }
}

async function combineRequestCode() {
  combineStatus("Sending a code…", "busy");
  try {
    await apiJSON("/api/email/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email: combine.email }),
    });
    combineStatus("We sent another code to prove that account is yours — check your email.", "");
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t send the code — try again.", "error");
  }
}

// The prove-by-code verify runs in SIGN-IN mode (link:false): the answer is
// the absorbed account's token + proof, held in memory only (see combine).
async function combineCodeVerify(e) {
  e.preventDefault();
  const code = $("combine-code-input").value.trim();
  const btn = $("combine-code-verify");
  btn.disabled = true;
  btn.classList.add("loading");
  combineStatus("Checking your code…", "busy");
  const spinFloor = new Promise((r) => setTimeout(r, 900)); // same floor as the door
  try {
    const [res] = await Promise.all([apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email: combine.email, code }),
    }), spinFloor]);
    combine.absorbedToken = res.token;
    combine.absorbedProof = res.proof;
    combine.absorbedExpires = Date.now() + PROOF_TTL_MS;
    combineStatus("");
    combineVaultStage();
  } catch (err) {
    combineStatus((err && err.message) || "That code didn’t work — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

// The prove-by-Apple leg: a full round trip carrying the merge-apple intent;
// finishSiwaMergeProve picks the return up and re-enters the step proven.
function combineAppleProve(e) {
  startAppleSignIn(e, { intent: "merge-apple" });
}

// kindGlyph clones a kind's brand mark from its all-ways button — one
// source per glyph (static, in-code SVG), sized for inline button use.
function kindGlyph(kind) {
  const src = $("otherways-" + (kind === "siwa" ? "apple" : kind));
  const svg = src && src.querySelector("svg");
  if (!svg) return null;
  const c = svg.cloneNode(true);
  c.classList.remove("pk-ico");
  c.classList.add("btn-ico");
  return c;
}

// Stage B: the absorbed account's saved spaces. Nothing to move (no blob)
// skips straight to the merge; a real blob offers the honest choices —
// unlock with ITS passkey and bring them over, or (behind an inline
// are-you-sure) combine without them, destroying its sealed list.
async function combineVaultStage() {
  $("combine-prove").classList.add("hidden");
  $("combine-code").classList.add("hidden");
  $("combine-apple-go").classList.add("hidden");
  $("combine-oidc-go").classList.add("hidden");
  $("combine-skip-confirm").classList.add("hidden");
  combineStatus("Checking the other account’s spaces…", "busy");
  let got;
  try {
    got = await fetchBlob(combine.absorbedToken);
    if (got) {
      const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + combine.absorbedToken } });
      combine.absorbedPasskeyIds = (r.anchors || []).filter((x) => x.kind === "passkey").map((x) => x.id);
    }
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t reach the other account — try again.", "error");
    return;
  }
  if (!got) { combineFinish(0); return; } // (a) nothing to move
  combine.absorbedBlob = got;
  combineStatus("");
  // This browser may already open the other account's list — it was signed
  // in to it before, and its device key holds a wrap there. Then no passkey
  // is needed at all, which is the usual case now passkeys are optional.
  device = device || await ensureDevice();
  combine.absorbedDeviceDek = device ? await unlockWithDevice(unpackBlob(got.bytes).keys, device) : null;
  const canDevice = !!combine.absorbedDeviceDek;
  const canCeremony = !!window.PublicKeyCredential && combine.absorbedPasskeyIds.length > 0;
  // The union needs the SURVIVOR side open too: its DEK in hand and at least
  // one wrapped copy of it to seal under (a keys-less PUT would mint a blob
  // nobody could ever open).
  const canUnion = !!dekKey && !!vault && Object.keys(vault.keys || {}).length > 0;
  $("combine-vault").classList.remove("hidden");
  $("combine-unlock").classList.toggle("hidden", !((canDevice || canCeremony) && canUnion));
  $("combine-unlock").textContent = canDevice ? "Bring its spaces over" : "Unlock its spaces with its passkey";
  $("combine-skip").classList.remove("hidden");
  const note = $("combine-vault-note");
  if (canDevice && canUnion) {
    note.textContent = "The other account has saved spaces, and this browser can open them. They’ll move over with everything else.";
    $("combine-unlock").focus();
  } else if (canCeremony && canUnion) {
    note.textContent = "The other account has saved spaces. Unlock them with that account’s passkey and they’ll move over with everything else.";
    $("combine-unlock").focus();
    prefetchLogin(); // the unlock ceremony wants gesture-fresh options
  } else if (!canUnion) {
    note.textContent = "The other account has saved spaces, but your own spaces are locked right now, so they can’t be brought over. Go back and unlock your spaces with your passkey first — or combine without its spaces.";
    $("combine-skip").focus();
  } else {
    // Never steer toward the destructive skip: the list isn't lost, it's just
    // locked to that account's own devices. Say how to bring it, and leave
    // focus on the way back.
    note.textContent = "The other account has saved spaces, but nothing on this browser can open them. To bring them over, add a passkey to that account on a device where its spaces open, then combine again. Or combine without them.";
    $("combine-back").focus();
  }
}

// combineUnlock runs the ABSORBED account's passkey ceremony, decrypts its
// vault, unions it into the survivor's (survivor wins ties, tombstones from
// either side hold, exactly saveVault's race rules), re-encrypts under the
// survivor's DEK, deletes the absorbed blob, then merges.
async function combineUnlock() {
  const btn = $("combine-unlock");
  btn.disabled = true;
  if (combine.absorbedDeviceDek) { await combineAbsorb(combine.absorbedDeviceDek, null); return; }
  combineStatus("Confirm with the OTHER account’s passkey…", "busy");
  let fin;
  try {
    fin = await runLogin(loginBegin);
  } catch (e) {
    combineStatus(friendlyCeremonyError(e, "signin").message, "error");
    prefetchLogin();
    btn.disabled = false;
    return;
  }
  prefetchLogin(); // options were spent either way
  // The ceremony MUST land on the absorbed account — its credential ids are
  // exactly the passkey ids its anchors listing gave us. A miss means the
  // wrong passkey was picked (likely this account's own): explain and retry.
  if (!combine.absorbedPasskeyIds.includes(fin.credId)) {
    combineStatus("That passkey opens a different account — choose the OTHER account’s passkey and try again.", "error");
    btn.disabled = false;
    return;
  }
  // Freshest absorbed credentials win (the ceremony just minted a proof).
  combine.absorbedToken = fin.token;
  combine.absorbedProof = fin.proof;
  combine.absorbedExpires = Date.now() + PROOF_TTL_MS;
  try {
    if (!fin.prf) throw new Error("That passkey can’t unlock spaces in this browser — try it on another device, or combine without its spaces.");
    const kek = await kekFromPRF(fin.prf);
    const wrapped = unpackBlob(combine.absorbedBlob.bytes).keys[fin.credId];
    if (!wrapped) throw new Error("That passkey can’t unlock the other account’s spaces.");
    const absDek = await unwrapDEK(wrapped, kek);
    await combineAbsorb(absDek, { credId: fin.credId, kek });
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t bring its spaces over.", "error");
    btn.disabled = false;
  }
}

// combineAbsorb opens the absorbed list with its DEK (from this browser's
// key, or the absorbed passkey's ceremony), unions it into the survivor's,
// and finishes the merge. passkey, when the DEK came from one, also gets a
// wrap of the SURVIVOR's DEK so that passkey opens the combined list.
async function combineAbsorb(absDek, passkey) {
  const btn = $("combine-unlock");
  try {
    const opened = await openBlob(combine.absorbedBlob.bytes, absDek);
    combineStatus("Bringing its spaces over…", "busy");
    // Union under saveVault's rules: absorbed first, survivor overlays
    // (survivor wins ties by url); tombstones from either side hold unless
    // the SURVIVOR's live list still carries the entry.
    const before = (vault.obj.servers || []).length;
    const merged = new Map((opened.obj.servers || []).map((sv) => [sv.url, sv]));
    for (const sv of vault.obj.servers || []) merged.set(sv.url, sv);
    const removed = mergeRemoved(opened.obj.removed, vault.obj.removed)
      .filter((t) => !(vault.obj.servers || []).some((sv) => sv.url === t.url));
    vault.obj.servers = [...merged.values()].filter((sv) => !removed.some((t) => t.url === sv.url));
    if (removed.length) vault.obj.removed = removed; else delete vault.obj.removed;
    // Method labels ride the union too: absorbed first, survivor overlays —
    // the moved-over anchors keep the names their old account gave them.
    const labels = { ...(opened.obj.methods || {}), ...(vault.obj.methods || {}) };
    if (Object.keys(labels).length) vault.obj.methods = labels;
    const movedSpaces = vault.obj.servers.length - before;
    // The absorbed passkey just proved AND unlocked — after the merge it
    // signs into the survivor, so wrap the survivor's DEK for it too: it
    // should OPEN the combined list, not hit the sealed prompt.
    if (passkey) vault.keys[passkey.credId] = await wrapDEK(dekKey, passkey.kek);
    await saveVault(); // CAS PUT of the survivor's union, retrying once
    await deleteAbsorbedBlob(); // client-first ordering: emptied before merge
    combineFinish(movedSpaces);
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t bring its spaces over.", "error");
    btn.disabled = false;
  }
}

// The skip path's inline are-you-sure: destroying the absorbed account's
// sealed spaces list must be an explicit, plainly-worded beat of its own.
function combineSkip() {
  $("combine-unlock").classList.add("hidden");
  $("combine-skip").classList.add("hidden");
  $("combine-skip-confirm").classList.remove("hidden");
  $("combine-skip-yes").focus();
}

async function combineSkipYes() {
  const btn = $("combine-skip-yes");
  btn.disabled = true;
  combineStatus("Clearing its spaces list…", "busy");
  try {
    await deleteAbsorbedBlob();
    combineFinish(0);
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t clear the other account’s spaces list.", "error");
  } finally {
    btn.disabled = false;
  }
}

// deleteAbsorbedBlob is the ceremony-gated DELETE /api/blob, authed by the
// ABSORBED side's proof — merge.go's precondition (client-first ordering).
async function deleteAbsorbedBlob() {
  if (!absorbedProofFresh()) {
    openCombineStep(); // stale other-side proof: prove again, then retry
    combineStatus("That took a while — prove the other account again first.", "error");
    throw new Error("prove the other account again first");
  }
  const res = await fetch("/api/blob", { method: "DELETE", headers: { "X-Ceremony-Proof": combine.absorbedProof } });
  if (!res.ok && res.status !== 404) {
    throw new Error(((await res.text().catch(() => "")) || "").trim() || "Couldn’t clear the other account’s spaces list.");
  }
}

// Stage C: the merge itself — both sides' fresh proofs (merge.go's
// both-sides-proofs auth), then the plain-words outcome back on the list.
async function combineFinish(movedSpaces = 0) {
  if (!combine) { backToMethodsList("", "", { reload: false }); return; }
  const sp = freshProof();
  if (!sp) {
    // The SURVIVOR's proof lapsed mid-combine: the confirm step runs, then
    // finishes right here (memory-only intent — a confirm-with-Apple trip
    // would lose the combine context, and intentToken serializes this to
    // nothing on purpose).
    pendingIntent = { kind: "combine-finish", movedSpaces };
    openMethodsConfirmStep("That took a while — confirm it’s you again to finish combining.");
    return;
  }
  if (!absorbedProofFresh()) {
    openCombineStep();
    combineStatus("That took a while — prove the other account again first.", "error");
    return;
  }
  showMethodsScreen("methods-combine");
  combineStatus("Combining the accounts…", "busy");
  let res;
  try {
    res = await fetch("/api/account/merge", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + state.token,
        "X-Ceremony-Proof": sp,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ absorb_proof: combine.absorbedProof }),
    });
  } catch {
    combineStatus("Couldn’t reach the server — try again.", "error");
    return;
  }
  if (!res.ok) {
    // The server's plain refusals verbatim (same-account, still-holds-a-
    // backup, a stale proof), landed on this step for another go.
    combineStatus(((await res.text().catch(() => "")) || "").trim() || "Couldn’t combine the accounts.", "error");
    return;
  }
  const body = await res.json().catch(() => ({}));
  const movedMethods = (body.moved && (body.moved.anchors || 0) + (body.moved.passkeys || 0)) || 0;
  let msg = "Accounts combined — " + movedMethods.toLocaleString() + " sign-in method" +
    (movedMethods === 1 ? "" : "s") + " moved";
  if (movedSpaces > 0) {
    msg += ", " + movedSpaces.toLocaleString() + " space" + (movedSpaces === 1 ? "" : "s") + " brought over";
  }
  msg += ".";
  combine = null;
  backToMethodsList(msg, "ok"); // reloads the anchors — the moved methods appear
  if (movedSpaces > 0 && vault) provisioned = null; // the ledger may know the new spaces
}

// ---- 🤖 phrase sign-in (phrase.js, phraseauth.js, phrasecard.js) -----------------
//
// A generated word phrase is one more way in, with both jobs: a DOOR (it
// signs in and mints a ceremony proof, like every other door — phrase.go)
// and a KEY (its KEK wraps the DEK as the vault's "phrase/v1" entry). The
// screens follow the signed-off mockups (docs/onboarding-flows/phrase):
//   A/D  "Use a secure phrase" in the all-ways step (or leading, last-used)
//   F    the sealed card's phrase unlock — only when the vault has a wrap
//   G    Ways to unlock: add / replace / remove
//   B/C  the make → save card
//   E/H  the nudges: a key that can't unlock, and "only this browser"
// The phrase, the seed, the signing key and the KEK never leave this tab
// and are never stored; every use re-derives (PBKDF2-600k) and drops.
//
// ONE entry form serves every place a phrase is typed — the main card when
// it leads, the door step, the sealed card, the confirm step — and moves
// between them; phraseEntryMode says which job a submit does.

// Every phrase call reports a removed session the same way as everything
// else here (sessionreuse.js), then goes on as a plain fetch.
const phraseDeps = {
  fetch: async (...a) => { const r = await fetch(...a); checkRemoved(r); return r; },
};

let phraseEntry = null;    // the mounted entry form (mountPhraseEntry)
let phraseEntryMode = "door"; // "door" | "sealed" | "confirm"
let phraseCard = null;     // the mounted make card (mountPhraseCard), per opening
let phraseMakeFrom = "devices"; // where Back / Done return: "devices" | "vault" | "methods"
let sealedInfo = { phrase: false, passkey: null }; // what the sealed vault's keys map offers
let armedPhraseRemove = false;
const PHRASE_PROOF_MIN_MS = 3 * 60 * 1000; // a card opens only with this much proof left

function userError(msg) {
  const e = new Error(msg);
  e.userMessage = msg;
  return e;
}

// moveEntry parks the one entry form in a slot and says what it's for.
function moveEntry(slotId, mode) {
  phraseEntryMode = mode;
  $(slotId).append($("phrase-entry"));
  phraseEntry.reset();
}

function mountPhraseEntryOnce() {
  if (phraseEntry) return;
  phraseEntry = mountPhraseEntry($("phrase-entry"), {
    device: "browser",
    onSubmit: (canonical) => {
      if (phraseEntryMode === "sealed") return unlockSealedWithPhrase(canonical);
      if (phraseEntryMode === "confirm") return confirmWithPhrase(canonical);
      return signInWithPhrase(canonical);
    },
  });
}

// A meaningful arrival earns a beat (700–1200ms): the remembered line reads
// before the list replaces it.
const PHRASE_BEAT_MS = 900;
const beat = () => new Promise((r) => setTimeout(r, PHRASE_BEAT_MS));

// The door (A, D): sign in with the phrase, then open the list with its wrap.
async function signInWithPhrase(canonical) {
  setSignedOutBusy(true);
  try {
    const derived = await derivePhrase(canonical);
    const res = await phraseLogin(derived, phraseDeps);
    state.token = res.token;
    noteProof(res.proof);
    markSignedIn("phrase");
    persistSession(res.token, "phrase");
    dekKey = null;
    const got = await fetchBlob(res.token);
    let opened = false;
    if (got) {
      const keys = unpackBlob(got.bytes).keys;
      if (hasPhraseEntry(keys)) {
        try {
          const dek = await unwrapDEKWithPhrase(keys[PHRASE_ENTRY], derived.kek);
          const o = await openBlob(got.bytes, dek);
          await adoptDEK(dek); // a phrase wrap can't be forged without the phrase
          vault = { obj: o.obj, keys: o.keys, version: got.version };
          opened = true;
        } catch { /* a wrap this phrase can't open — fall through to this browser's own */ }
      }
      if (!opened) opened = await openWithThisDevice(got);
    }
    await beat();
    setSignedOutBusy(false);
    resetPhraseStep();
    if (!got) { await startFreshVault(null); showVault(); return; }
    if (!opened) { vault = null; showSealedVault(); return; }
    showVault();
    vaultStatus(pt("signin.remembered", { device: "browser" }), "ok");
    ensureDeviceWrap({ explicit: true }).then(showVaultIfVisible).catch(() => {});
  } catch (e) {
    setSignedOutBusy(false);
    throw e;
  }
}

function openPhraseStep() {
  mountPhraseEntryOnce();
  resetOtherWays();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  setStatus("");
  moveEntry("phrase-step-slot", "door");
  $("phrase-step").classList.remove("hidden");
  phraseEntry.focus();
}

function closePhraseStep() {
  resetPhraseStep();
  openOtherWays();
  $("otherways-phrase").focus();
}

function resetPhraseStep() {
  $("phrase-step").classList.add("hidden");
}

// composePhraseDoor: when the phrase is this browser's last-used door, the
// field itself leads the main card (the mockup's "Last used: Phrase").
function composePhraseDoor(primary) {
  const slot = $("phrase-door-main");
  const leads = primary === "phrase";
  slot.classList.toggle("hidden", !leads);
  if (leads) { mountPhraseEntryOnce(); moveEntry("phrase-door-main", "door"); }
}

// ---- F: the sealed card --------------------------------------------------------

// paintSealedOptions: which other unlocks this account offers here. The
// phrase option shows only when the SERVER lists a phrase (decision 4 — its
// one bit of truth) AND the vault carries its wrap (what the unlock needs);
// the quiet password-manager link only when a key's wrap is there.
async function paintSealedOptions() {
  sealedInfo = { phrase: false, passkey: null };
  paintNewDevice();
  try {
    if (!state.token) return;
    const [got] = await Promise.all([fetchBlob(state.token), ensureAnchorsFresh()]);
    const keys = got ? unpackBlob(got.bytes).keys : {};
    sealedInfo = {
      phrase: serverHasPhrase() && hasPhraseEntry(keys),
      passkey: Object.keys(keys).some((k) => keyEntryKind(k) === "passkey"),
    };
  } catch { /* offline or removed — the approve door still stands */ }
  paintNewDevice();
}

// serverHasPhrase: the anchors listing's phrase row (anchors.go) — the
// server's word, not a guess from the vault header.
function serverHasPhrase() {
  return !!(anchors && anchors.some((a) => a.kind === "phrase"));
}

// ensureAnchorsFresh reloads the anchors listing (quietly).
async function ensureAnchorsFresh() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    anchors = r.anchors || [];
  } catch { /* the last listing (or none) stands */ }
}

function openSealedPhrase() {
  mountPhraseEntryOnce();
  moveEntry("sealed-phrase-slot", "sealed");
  $("sealed-phrase-slot").classList.remove("hidden");
  $("sealed-phrase-cancel").classList.remove("hidden");
  paintNewDevice();
  phraseEntry.focus();
}

function closeSealedPhrase() {
  $("sealed-phrase-slot").classList.add("hidden");
  $("sealed-phrase-cancel").classList.add("hidden");
  paintNewDevice();
  if (!$("sealed-phrase").classList.contains("hidden")) $("sealed-phrase").focus();
}

// unlockSealedWithPhrase opens THIS account's stored vault with the phrase —
// no server call beyond the blob read: the wrap opening IS the check (and a
// phrase wrap can't be forged without the phrase, so the DEK it yields is
// trusted like a passkey's). Wrong phrases count down locally the same way
// the door does (phrasecard.js).
async function unlockSealedWithPhrase(canonical) {
  const got = await fetchBlob(state.token);
  const keys = got ? unpackBlob(got.bytes).keys : {};
  if (!got || !hasPhraseEntry(keys)) throw phraseError("not-matched");
  const derived = await derivePhrase(canonical);
  let dek;
  try {
    dek = await unwrapDEKWithPhrase(keys[PHRASE_ENTRY], derived.kek);
  } catch {
    throw phraseError("not-matched");
  }
  const o = await openBlob(got.bytes, dek);
  await adoptDEK(dek);
  vault = { obj: o.obj, keys: o.keys, version: got.version };
  await beat();
  $("sealed-phrase-slot").classList.add("hidden");
  $("sealed-phrase-cancel").classList.add("hidden");
  showVault();
  vaultStatus(pt("signin.remembered", { device: "browser" }), "ok");
  ensureDeviceWrap({ explicit: true }).then(showVaultIfVisible).catch(() => {});
}

// ---- the confirm step's phrase rung --------------------------------------------

// confirmWithPhrase: a fresh phrase sign-in, keeping ONLY its proof (the
// tab's session stays as it is — exactly the passkey rung's rule).
async function confirmWithPhrase(canonical) {
  const derived = await derivePhrase(canonical);
  const { proof } = await phraseLogin(derived, phraseDeps);
  noteProof(proof);
  $("methods-cphrase").classList.add("hidden");
  resumeIntent();
}

function openConfirmPhrase() {
  mountPhraseEntryOnce();
  $("methods-confirm-phrase").classList.add("hidden");
  moveEntry("methods-cphrase", "confirm");
  $("methods-cphrase").classList.remove("hidden");
  phraseEntry.focus();
}

// accountHasPhrase: the server's listing decides (one bit of documented
// metadata); before it has loaded, an open vault's wrap stands in.
function accountHasPhrase() {
  if (anchors) return serverHasPhrase();
  return !!(vault && hasPhraseEntry(vault.keys)) || sealedInfo.phrase;
}

// ---- B/C: making a phrase --------------------------------------------------------

// canMakePhrase: only where the spaces are already open AND saved — a
// phrase is another key to the same lock, so the lock must be open to cut
// it, and the server takes the phrase only with the vault write that
// carries its wrap.
function canMakePhrase() {
  return !!(vault && dekKey && vault.version !== "0");
}

// startPhrase is every "Make a phrase" / "Add a phrase" / "Replace your
// phrase": adding a way in needs a fresh proof (phrase.go — a link token
// alone never may), so the confirm step runs first when the pocket can't
// cover the time it takes to make one.
async function startPhrase(mode, from) {
  phraseMakeFrom = from;
  if (!canMakePhrase()) return;
  if (freshProofFor(PHRASE_PROOF_MIN_MS)) { openPhraseMake(mode); return; }
  await ensureAnchorsForConfirm();
  hideVault();
  $("devices").classList.add("hidden");
  pendingIntent = { kind: mode + "-phrase", from };
  openMethodsConfirmStep();
}

// ensureAnchorsForConfirm: the confirm step offers the doors this account
// actually has (its anchors listing) — load it when nothing has yet, so a
// phrase change from the spaces list or Ways to unlock never sees the
// Apple-only fallback.
async function ensureAnchorsForConfirm() {
  if (anchors) return;
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    anchors = r.anchors || [];
  } catch { /* the confirm step's own fallback stands */ }
}

// The account's password-manager tag (phrase.js newAccountTag) — kept from
// the vault, or made now and saved with the phrase.
let pendingAccountTag = "";
function phraseAccountTag() {
  const have = accountTagOf(vault && vault.obj);
  if (have) return have;
  if (!pendingAccountTag) pendingAccountTag = newAccountTag();
  return pendingAccountTag;
}

function openPhraseMake(mode) {
  hideVault();
  for (const s of METHOD_SCREENS) $(s).classList.add("hidden");
  $("devices").classList.add("hidden");
  const title = $("phrase-make-title");
  const titled = mode === "add" || mode === "replace";
  title.classList.toggle("hidden", !titled);
  title.textContent = mode === "replace" ? pt("manage.replace") : titled ? pt("manage.add") : "";
  $("phrase-replace-note").classList.toggle("hidden", mode !== "replace");
  $("phrase-make-back").setAttribute("aria-label",
    phraseMakeFrom === "vault" ? "Back to your spaces" : phraseMakeFrom === "methods" ? "Back to sign-in options" : "Back to ways to unlock");
  $("phrase-make").classList.remove("hidden");
  phraseCard = mountPhraseCard($("phrase-card"), {
    heading: titled ? "h3" : "h2",
    username: phraseUsername(pt("save.username"), phraseAccountTag()),
    onSave: savePhrase,
    onDone: () => closePhraseMake(true),
  });
  if (titled) title.focus(); else phraseCard.focus();
}

function closePhraseMake(saved) {
  $("phrase-make").classList.add("hidden");
  $("phrase-card").replaceChildren();
  phraseCard = null;
  if (phraseMakeFrom === "methods") {
    showMethodsScreen("methods");
    $("methods-title").focus();
    loadAnchors();
  } else if (phraseMakeFrom === "vault") {
    showVault();
    $("account-menu-btn").focus();
  } else {
    openDevices();
    if (saved) devicesFlash(pt("save.done"));
  }
}

// savePhrase: derive, wrap the DEK under the phrase KEK, and register the
// phrase WITH the vault write that carries its wrap (one server step —
// phrase.go). Re-read and re-applied on a save race, so another device's
// save is never lost to it.
async function savePhrase(canonical) {
  const proof = freshProof();
  if (!proof) throw userError("That took a little while — confirm it’s you again, then make your phrase.");
  const derived = await derivePhrase(canonical);
  const wrap = await wrapDEKForPhrase(dekKey, derived.kek);
  const tag = phraseAccountTag();
  const registerer = await phraseRegisterer(derived, phraseDeps);
  try {
    for (let attempt = 0; attempt < 3; attempt++) {
      const got = await fetchBlob(state.token);
      if (!got) throw userError("Your spaces aren’t saved yet — save one first, then make your phrase.");
      const o = await openBlob(got.bytes, dekKey);
      const next = withPhraseWrap({ obj: o.obj, keys: o.keys }, wrap, Date.now(), tag);
      const sealed = await sealBlob(next.obj, dekKey, next.keys);
      try {
        const { version } = await registerer.register({ token: state.token, proof, blob: sealed, ifMatch: got.version });
        vault = { obj: next.obj, keys: next.keys, version };
        pendingAccountTag = "";
        anchors = null; // the listing now has a phrase row — re-read when next needed
        return;
      } catch (e) {
        if (e && e.code === "vault-changed") continue;
        if (e && e.code === "confirm") throw userError("That took a little while — confirm it’s you again, then make your phrase.");
        if (e && e.code === "phrase-taken") throw userError("That phrase can’t be used — go back and swap a word.");
        throw e;
      }
    }
    throw userError("Couldn’t save your phrase — try again.");
  } finally {
    registerer.done(); // the signing seed is zeroed whatever happened
  }
}

// ---- G: the phrase in Ways to unlock ------------------------------------------------

function devicesFlash(msg) {
  const el = $("devices-flash");
  el.textContent = msg || "";
  el.className = "status" + (msg ? " ok" : "");
}

function fmtPhraseDate(ms) {
  const d = new Date(ms);
  const opts = { day: "numeric", month: "short" };
  if (d.getFullYear() !== new Date().getFullYear()) opts.year = "numeric";
  return d.toLocaleDateString(undefined, opts);
}

function renderPhraseGroup() {
  const list = $("wu-phrase-list");
  list.textContent = "";
  const has = accountHasPhrase();
  const ul = document.createElement("ul");
  ul.className = "methods";
  const li = document.createElement("li");
  li.dataset.key = "phrase";
  const main = document.createElement("div");
  main.className = "method-main";
  const name = document.createElement("span");
  name.className = "method-name";
  name.textContent = pt("manage.phrase");
  const sub = document.createElement("span");
  sub.className = "method-added";
  const added = has ? phraseAddedAt(vault.obj) : 0;
  sub.textContent = has
    ? (added ? pt("manage.phrase.set", { date: fmtPhraseDate(added) }) : "Opens your spaces on any device.")
    : pt("manage.phrase.none");
  main.append(name, sub);
  li.append(main);
  if (has && canMakePhrase()) {
    if (armedPhraseRemove) {
      li.classList.add("armed");
      const why = document.createElement("p");
      why.className = "row-confirm";
      why.id = "phrase-remove-confirm";
      why.textContent = "Remove your phrase? It will stop signing you in and stop opening your spaces.";
      const yes = document.createElement("button");
      yes.type = "button";
      yes.className = "pill danger-ink";
      yes.textContent = "Remove";
      yes.setAttribute("aria-label", "Yes, remove your phrase");
      yes.setAttribute("aria-describedby", why.id);
      yes.addEventListener("click", () => startRemovePhrase());
      const no = document.createElement("button");
      no.type = "button";
      no.className = "pill";
      no.textContent = "Keep";
      no.setAttribute("aria-label", "Keep your phrase");
      no.addEventListener("click", () => { armedPhraseRemove = false; renderPhraseGroup(); focusPhraseRow(); });
      li.append(yes, no, why);
    } else {
      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "pill";
      rm.textContent = "Remove";
      rm.setAttribute("aria-label", "Remove your phrase");
      rm.addEventListener("click", () => { armedPhraseRemove = true; renderPhraseGroup(); focusPhraseRow(); });
      li.append(rm);
    }
  }
  ul.append(li);
  list.append(ul);
  const go = $("wu-phrase-go");
  go.textContent = pt(has ? "manage.replace" : "manage.add");
  go.classList.toggle("hidden", !canMakePhrase());
}

function focusPhraseRow() {
  const b = $("wu-phrase-list").querySelector("button");
  if (b) b.focus(); else $("devices-title").focus();
}

// The password-manager group: every key the account has saved in a manager
// (its sign-in methods' passkeys), marked by what it can do — open the
// spaces (a wrap in the vault) or only sign in (no PRF). Names come from
// the encrypted method labels; the plain fallback never says "passkey".
let pmAnchors = null;
async function loadPmAnchors() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    anchors = r.anchors || []; // the confirm step reads the same listing
    pmAnchors = anchors.filter((a) => a.kind === "passkey");
  } catch { pmAnchors = null; }
  if (!$("devices").classList.contains("hidden")) { renderPmGroup(); renderPhraseGroup(); }
}

function renderPmGroup() {
  const keys = (vault && vault.keys) || {};
  const ids = new Set((pmAnchors || []).map((a) => a.id));
  for (const k of Object.keys(keys)) if (keyEntryKind(k) === "passkey") ids.add(k);
  const box = $("wu-pm-list");
  box.textContent = "";
  $("wu-pm").classList.toggle("hidden", !ids.size);
  if (!ids.size) return;
  const ul = document.createElement("ul");
  ul.className = "methods";
  for (const id of ids) {
    const opens = !!keys[id];
    const li = document.createElement("li");
    const main = document.createElement("div");
    main.className = "method-main";
    const name = document.createElement("span");
    name.className = "method-name";
    name.textContent = methodLabel("passkey/" + id) || "A key in your password manager";
    const badge = document.createElement("span");
    badge.className = "method-added wu-badge " + (opens ? "opens" : "signs");
    const glyph = document.createElement("span");
    glyph.setAttribute("aria-hidden", "true");
    glyph.textContent = opens ? "✓" : "ⓘ";
    badge.append(glyph, document.createTextNode(" " + pt(opens ? "manage.pm.opens" : "manage.pm.signsOnly")));
    main.append(name, badge);
    li.append(main);
    ul.append(li);
  }
  box.append(ul);
}

async function startRemovePhrase() {
  armedPhraseRemove = false;
  if (unlockCount(vault && vault.keys) < 2) {
    renderPhraseGroup();
    devicesStatus("That’s the only thing that can open your spaces — add another way to unlock before removing it.", "error");
    return;
  }
  const p = freshProof();
  if (p) { doRemovePhrase(p); return; }
  await ensureAnchorsForConfirm();
  hideVault();
  $("devices").classList.add("hidden");
  pendingIntent = { kind: "remove-phrase", from: "devices" };
  openMethodsConfirmStep();
}

// doRemovePhrase drops the wrap and retires the phrase in one server step,
// re-read and re-applied on a save race; never removes the last way to
// open the spaces (the devices rule).
async function doRemovePhrase(proof) {
  devicesStatus("Removing…", "busy");
  try {
    for (let attempt = 0; attempt < 3; attempt++) {
      const got = await fetchBlob(state.token);
      if (!got) throw userError("Couldn’t remove it.");
      const o = await openBlob(got.bytes, dekKey);
      const next = withoutPhrase({ obj: o.obj, keys: o.keys });
      if (!Object.keys(next.keys).length) {
        throw userError("That’s the only thing that can open your spaces — add another way to unlock before removing it.");
      }
      const sealed = await sealBlob(next.obj, dekKey, next.keys);
      // Always the server: the vault header can't say whether the phrase
      // still signs in — only home knows, and only its remove retires it.
      try {
        const { version } = await phraseRemove({ token: state.token, proof, blob: sealed, ifMatch: got.version }, phraseDeps);
        vault = { obj: next.obj, keys: next.keys, version };
      } catch (e) {
        if (e && e.code === "vault-changed") continue;
        if (e && e.code === "last-method") {
          throw userError("That’s the last way into your account — add another way to sign in before removing it.");
        }
        if (!(e && e.code === "no-phrase")) throw e;
        // Already gone at home: just make sure no wrap is left behind.
        if (hasPhraseEntry(o.keys)) {
          const v = await putBlob(state.token, sealed, got.version);
          if (v === null) continue;
          vault = { obj: next.obj, keys: next.keys, version: v };
        } else {
          vault = { obj: o.obj, keys: o.keys, version: got.version };
        }
      }
      anchors = null;
      await ensureAnchorsFresh();
      renderDevices();
      devicesStatus("Removed.", "ok");
      $("devices-title").focus();
      return;
    }
    throw userError("Couldn’t remove it.");
  } catch (e) {
    if (e && e.removed) return;
    renderDevices();
    devicesStatus((e && e.userMessage) || "Couldn’t remove it.", "error");
  }
  $("devices-title").focus();
}

// leavePasskeyStep: the add-a-key step's way out, back where it came from.
function leavePasskeyStep() {
  if (passkeyFlavour === "unlock") {
    passkeyFlavour = "signin";
    for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden");
    openDevices();
    return;
  }
  backToMethodsList("", "", { reload: false });
}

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

  const box = $("spaces");
  box.textContent = "";

  // Archived spaces are pulled out first — hidden from the main list, reachable
  // through the "Archived (N)" affordance at the foot.
  const { active, archived } = partitionArchived(vault.obj.servers || []);

  // A just-archived space leaves an inline "Archived · Undo" banner (never a
  // floating toast); it survives re-renders and auto-clears on a timer.
  if (pendingUndo) box.append(undoBanner());

  // Fuzzy search filters the active lists. It only appears once there's enough
  // to sift through; while a query is active, reordering is off (dragging a
  // filtered subset would be ambiguous) so the grips are hidden.
  const search = $("space-search");
  search.classList.toggle("hidden", active.length < 4);
  const query = search.classList.contains("hidden") ? "" : search.value.trim();

  // The invite-only card belongs only to the truly-empty state — someone
  // with archived spaces already has Eleven.
  $("invite-note").classList.toggle("hidden", !!(active.length || archived.length));
  if (!active.length) {
    box.append(emptyLine(archived.length
      ? "All your spaces are archived — open the archive to bring one back."
      : "None (yet). Creating is invite-only for now."));
    // Truly empty + signed in through an anchor: this may be the wrong-door
    // landing — their spaces could live under an older passkey account.
    const m = sessionMethod();
    if (!archived.length && m && m !== "passkey" && window.PublicKeyCredential)
      box.append(bringOverLine());
  } else {
    const servers = query ? filterServers(active, query) : active;
    if (!servers.length) {
      box.append(emptyLine("No spaces match “" + query + "”."));
    } else {
      const sortable = !query;
      // Two independently-sorted lists: Starred (→ the app's rail) and the rest
      // (→ a "more" affordance). Headings appear only once something's starred.
      const { starred, others } = partitionServers(servers);
      if (starred.length) {
        box.append(sectionHeading("Starred"), serverList(starred, sortable));
        if (others.length) box.append(sectionHeading("More"));
      }
      if (others.length) box.append(serverList(others, sortable));
    }
  }

  if (archived.length) box.append(archivedButton(archived.length));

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
    paidCreateSession = "";
    paidCreateRegion = "";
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
    upgradedHost = "";
    setTimeout(() => { provisioned = null; if (vault && !$("vault").classList.contains("hidden")) showVault(); }, 5000);
  }

  // A pending #claim=<host> deep link resumes here, the first vault render
  // after sign-in — it needs only the account, not the provisioner ledger.
  const claiming = !!claimLinkHost;
  consumeClaimLink();
  if (!claiming) consumeMakePhraseLink(); // 🤖 one deep link per render
  // 🤖 Signed in with a space invite in hand: the create is the next step,
  // once (Back from it lands on the list like any create).
  if (spaceInvite && !spaceInviteOpened && !claiming) {
    spaceInviteOpened = true;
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
  provisioned = {}; // in flight — re-renders don't refetch
  apiJSON("/api/spaces", { headers: { Authorization: "Bearer " + state.token } })
    .then((r) => {
      billingTiers = (r.billing && r.billing.tiers) || [];
      billingEnabled = billingTiers.length > 0;
      provisioned = {};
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
  upgradeLinkHost = "";
  history.replaceState(null, "", location.pathname + location.search);
  const s = (vault.obj.servers || []).find((sv) => {
    try { return new URL(sv.url).host.toLowerCase() === target; } catch { return false; }
  });
  const ledger = provisioned && provisioned[target];
  if (s && ledger && ledger.entitlement !== "paid") openUpgrade(s, true);
}

// ---- archive: undo banner + entry point --------------------------------------
// pendingUndo holds the pre-archive servers snapshot so a single tap fully
// restores the entry (its star + exact position), not just the archived flag.
let pendingUndo = null; // { name, prev } | null
let undoTimer = 0;

function clearUndo() {
  if (undoTimer) { clearTimeout(undoTimer); undoTimer = 0; }
  pendingUndo = null;
}

function undoBanner() {
  const p = document.createElement("p");
  p.className = "undo-note";
  const span = document.createElement("span");
  span.textContent = "Archived " + pendingUndo.name + ". ";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "linkish";
  btn.textContent = "Undo";
  btn.addEventListener("click", undoArchive);
  p.append(span, btn);
  return p;
}

// A muted archive-box glyph (static, in-code SVG — safe for innerHTML), matching
// the quiet grip: a lidded box with a handle slot.
const ARCHIVE_SVG =
  '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" ' +
  'stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">' +
  '<rect x="2" y="2.5" width="12" height="3" rx="0.8"/>' +
  '<path d="M3 5.5v7a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1v-7"/>' +
  '<path d="M6.3 8.3h3.4"/></svg>';

// The foot-of-list button that opens the archive; shown only when something's in
// it. The count keeps the archive discoverable without cluttering the main list.
function archivedButton(n) {
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "archived-open";
  btn.addEventListener("click", openArchive);
  const label = document.createElement("span");
  label.innerHTML = ARCHIVE_SVG;
  const text = document.createElement("span");
  text.textContent = "Archived (" + n + ")";
  label.append(text);
  const chev = document.createElement("span");
  chev.className = "chev";
  chev.setAttribute("aria-hidden", "true");
  chev.textContent = "›";
  btn.append(label, chev);
  return btn;
}

function archiveSpace(s) {
  clearUndo();
  const prev = vault.obj.servers;
  pendingUndo = { name: labelOf(s), prev }; // set before applyServers so the banner renders
  undoTimer = setTimeout(() => { pendingUndo = null; if (vault) showVault(); }, 8000);
  applyServers(setArchived(prev, s.url, true)); // re-renders (with the banner) + persists
}

function undoArchive() {
  if (!pendingUndo) return;
  const prev = pendingUndo.prev;
  clearUndo();
  applyServers(prev); // restore the exact prior array (star + position), re-render, persist
}

function emptyLine(text) {
  const p = document.createElement("p");
  p.className = "empty";
  p.textContent = text;
  return p;
}

// Which method is holding THIS session up — the persisted session records it;
// the last-signin marker covers a tab-only (unpersisted) session. "" when
// unknowable.
function sessionMethod() {
  const s = persistedSession();
  if (s && s.method) return s.method;
  try { return localStorage.getItem("home_last_signin") || ""; } catch { return ""; }
}

// The wrong-door landing: an Apple/email sign-in that resolves a brand-new
// account shows an empty list — but this person's spaces may live under the
// passkey they used before anchors existed. Offer the bridge in place: the
// ordinary passkey door, run from the signed-in view. signIn() touches no
// state until the ceremony succeeds, so cancelling leaves this session
// exactly as it was; success swaps to the passkey account, where Sign-in
// options → Add pulls this anchor over (the combine flow).
function bringOverLine() {
  const p = document.createElement("p");
  p.className = "empty";
  const b = document.createElement("button");
  b.type = "button";
  b.className = "passkey-link";
  b.textContent = "Sign in with your passkey";
  b.addEventListener("click", () => {
    b.disabled = true;
    vaultStatus("Confirming it’s you…", "busy");
    signIn().then(() => vaultStatus(""), () => {
      vaultStatus("That passkey didn’t confirm — nothing has changed.", "error");
    }).finally(() => { b.disabled = false; setSignedOutBusy(false); setStatus(""); });
  });
  p.append("Already have spaces? ", b, " to bring them over.");
  return p;
}

function sectionHeading(text) {
  const h = document.createElement("div");
  h.className = "spaces-head";
  h.textContent = text;
  return h;
}

// twinDetail is the address of a saved space whose label collides with another
// entry's (active or archived), else "" — the only on-screen use of a space's
// address in the list.
function twinDetail(s) {
  return spaceDetails((vault && vault.obj.servers) || []).get(s.url) || "";
}
// a11yLabelOf is labelOf plus the twin's address, so a screen reader's
// "Archive Unnamed space" buttons stay distinguishable too.
function a11yLabelOf(s) {
  const twin = twinDetail(s);
  return twin ? labelOf(s) + " (" + twin + ")" : labelOf(s);
}
function detailLine(text) {
  const d = document.createElement("span");
  d.className = "srv-detail";
  d.textContent = text;
  return d;
}

function serverList(group, sortable) {
  const ul = document.createElement("ul");
  ul.className = "servers";
  for (const s of group) ul.append(serverRow(s, sortable));
  return ul;
}

// A quiet 6-dot grip (static, in-code SVG — safe for innerHTML). iOS-style, it
// lives on the right so the star stays the left anchor; it surfaces on hover.
const GRIP_SVG =
  '<svg viewBox="0 0 10 16" width="10" height="16" aria-hidden="true">' +
  '<circle cx="2" cy="3" r="1.25"/><circle cx="8" cy="3" r="1.25"/>' +
  '<circle cx="2" cy="8" r="1.25"/><circle cx="8" cy="8" r="1.25"/>' +
  '<circle cx="2" cy="13" r="1.25"/><circle cx="8" cy="13" r="1.25"/></svg>';

function serverRow(s, sortable) {
  const li = document.createElement("li");
  li.dataset.url = s.url;

  const star = document.createElement("button");
  star.type = "button";
  star.className = "star" + (s.starred ? " on" : "");
  star.textContent = s.starred ? "★" : "☆";
  star.setAttribute("aria-label", (s.starred ? "Unstar " : "Star ") + a11yLabelOf(s));
  // Star/reorder act on the ACTIVE list only; archived entries ride along at the
  // tail untouched (they never render a star or grip).
  star.addEventListener("click", () => {
    const { active, archived } = partitionArchived(vault.obj.servers);
    applyServers([...toggleStar(active, s.url), ...archived]);
  });

  const main = document.createElement("div");
  main.className = "srv-main";
  const name = document.createElement("a");
  name.className = "name";
  // A clean browser has no per-space local session yet. The marker asks the
  // destination to begin its encrypted restore handoff instead of bouncing
  // straight back here; restore.js reuses this tab's unlocked home session.
  name.href = spaceRestoreURL(s.url);
  name.textContent = labelOf(s);
  // Spaces go by name here — the address stays off the row. 🤖 It survives
  // only on TWINS (two "Family"s, several unnamed), as a quiet visible line
  // (not a tooltip: touch and screen readers need it too) — the one thing
  // that tells them apart (serverlist.js spaceDetails).
  main.append(name);
  const twin = twinDetail(s);
  if (twin) main.append(detailLine(twin));

  // Billing state, for spaces this account created (the provisioner's ledger):
  // upgraded rows carry a quiet Supporter badge; free ones offer Upgrade.
  const ledger = billingEnabled && provisioned ? provisioned[hostOf(s.url)] : null;
  if (ledger && ledger.entitlement === "paid") {
    // The tier badge with Manage right beside it — the subscription's label
    // and its controls read as one unit.
    const row = document.createElement("span");
    row.className = "badge-row";
    const badge = document.createElement("span");
    badge.className = "supporter-badge";
    badge.textContent = tierName(ledger.tier);
    const manage = document.createElement("button");
    manage.type = "button";
    manage.className = "row-manage";
    manage.textContent = "Manage";
    manage.setAttribute("aria-label", "Manage the subscription for " + a11yLabelOf(s));
    manage.addEventListener("click", () => openPortal(hostOf(s.url), manage));
    row.append(badge, manage);
    // A cancelled subscription runs out at paid_until — say so, quietly.
    if (ledger.cancel_at_period_end && ledger.paid_until) {
      const ends = document.createElement("span");
      ends.className = "sub-ends";
      ends.textContent = "ends " + new Date(ledger.paid_until * 1000)
        .toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
      row.append(ends);
    }
    main.append(row);
  }

  // The storage meter's reading (spaces this account created; 0 = not yet
  // metered), with the space's storage allowance when one is set.
  const metered = provisioned ? provisioned[hostOf(s.url)] : null;
  if (metered && metered.storage_bytes > 0) {
    const usage = document.createElement("span");
    usage.className = "srv-usage";
    usage.textContent = metered.storage_cap > 0
      ? fmtBytes(metered.storage_bytes) + " of " + fmtBytes(metered.storage_cap) + " stored"
      : fmtBytes(metered.storage_bytes) + " stored";
    main.append(usage);
  }

  li.append(star, main);

  if (ledger && ledger.entitlement !== "paid") {
    const up = document.createElement("button");
    up.type = "button";
    up.className = "row-upgrade";
    up.textContent = "Upgrade";
    up.setAttribute("aria-label", "Upgrade " + a11yLabelOf(s));
    up.addEventListener("click", () => openUpgrade(s));
    li.append(up);
  }

  // Archive: a quiet box glyph that reveals on hover (like the grip). One tap
  // sets it aside (reversible via the inline Undo); no confirmation — the archive
  // is where the permanent, strongly-worded delete lives.
  const arch = document.createElement("button");
  arch.type = "button";
  arch.className = "row-archive";
  arch.setAttribute("aria-label", "Archive " + a11yLabelOf(s));
  arch.innerHTML = ARCHIVE_SVG;
  arch.addEventListener("click", () => archiveSpace(s));
  li.append(arch);

  // The drag handle: grab to reorder (pointer), or ↑/↓ when focused (keyboard) —
  // the a11y reorder fallback. Omitted while a search filter is active (you can't
  // meaningfully reorder a filtered subset).
  if (sortable) {
    const handle = document.createElement("button");
    handle.type = "button";
    handle.className = "drag-handle";
    handle.setAttribute("aria-label", "Reorder " + a11yLabelOf(s));
    handle.innerHTML = GRIP_SVG;
    handle.addEventListener("pointerdown", (e) => startDrag(e, li));
    handle.addEventListener("keydown", (e) => {
      const dir = e.key === "ArrowUp" ? -1 : e.key === "ArrowDown" ? 1 : 0;
      if (!dir) return;
      e.preventDefault();
      const { active, archived } = partitionArchived(vault.obj.servers);
      applyServers([...moveInGroup(active, s.url, dir), ...archived]);
      focusHandle(s.url); // re-render dropped focus; put it back on the moved row
    });
    li.append(handle);
  }

  return li;
}

function focusHandle(url) {
  for (const li of $("spaces").querySelectorAll("li")) {
    if (li.dataset.url === url) { li.querySelector(".drag-handle")?.focus(); return; }
  }
}

// ---- drag to reorder ----------------------------------------------------------
// Pointer-based (mouse + touch): the grabbed row lifts and follows the pointer
// while its siblings slide aside (FLIP). Drag is confined to its own list, so the
// Starred and other lists sort independently; the star toggle moves rows between
// them. prefers-reduced-motion drops the slide + settle animations.

let drag = null;

function startDrag(e, li) {
  if (e.pointerType === "mouse" && e.button !== 0) return;
  e.preventDefault();
  const handle = e.currentTarget;
  const rect = li.getBoundingClientRect();
  drag = { li, ul: li.parentElement, handle, pointerId: e.pointerId, grab: e.clientY - rect.top, moved: false };
  handle.setPointerCapture(e.pointerId);
  li.classList.add("dragging");
  handle.addEventListener("pointermove", onDragMove);
  handle.addEventListener("pointerup", endDrag);
  handle.addEventListener("pointercancel", endDrag);
}

function onDragMove(e) {
  if (!drag) return;
  drag.moved = true;
  const { li, ul } = drag;
  // Which sibling should we sit above? The first whose midpoint is below us.
  let ref = null;
  for (const r of ul.children) {
    if (r === li || r.tagName !== "LI") continue;
    const rc = r.getBoundingClientRect();
    if (e.clientY < rc.top + rc.height / 2) { ref = r; break; }
  }
  const changes = ref ? li.nextElementSibling !== ref : ul.lastElementChild !== li;
  if (changes) flipReorder(ul, li, () => (ref ? ul.insertBefore(li, ref) : ul.append(li)));
  // Glue the lifted row under the pointer (clear transform first to read its
  // natural post-reorder position).
  li.style.transition = "none";
  li.style.transform = "";
  const top = li.getBoundingClientRect().top;
  li.style.transform = "translateY(" + (e.clientY - drag.grab - top) + "px)";
}

function endDrag() {
  if (!drag) return;
  const { li, handle, pointerId, moved } = drag;
  handle.releasePointerCapture?.(pointerId);
  handle.removeEventListener("pointermove", onDragMove);
  handle.removeEventListener("pointerup", endDrag);
  handle.removeEventListener("pointercancel", endDrag);
  li.style.transition = reducedMotion() ? "none" : "transform 160ms ease";
  li.style.transform = ""; // settle back into the slot the finger left it in
  li.classList.remove("dragging");
  drag = null;
  if (moved) commitOrder();
}

// flipReorder runs `mutate` (the DOM reorder) and animates every row it displaced
// from its old position to its new one — the "slide aside" that makes the reorder
// read as physical rather than a jump. The dragged row is excluded (it's glued to
// the pointer separately).
function flipReorder(ul, exclude, mutate) {
  if (reducedMotion()) { mutate(); return; }
  const rows = [...ul.children].filter((el) => el.tagName === "LI" && el !== exclude);
  const before = new Map(rows.map((el) => [el, el.getBoundingClientRect().top]));
  mutate();
  for (const el of rows) {
    const dy = before.get(el) - el.getBoundingClientRect().top;
    if (!dy) continue;
    el.style.transition = "none";
    el.style.transform = "translateY(" + dy + "px)";
    requestAnimationFrame(() => {
      el.style.transition = "transform 160ms ease";
      el.style.transform = "";
    });
  }
}

// commitOrder reads the on-screen order back into the vault and saves — only if it
// actually changed (a grab-without-move shouldn't write).
function commitOrder() {
  const order = [];
  for (const ul of $("spaces").querySelectorAll("ul.servers")) {
    for (const li of ul.querySelectorAll("li")) order.push(li.dataset.url);
  }
  const { active, archived } = partitionArchived(vault.obj.servers || []);
  const next = orderServers(active, order);
  if (next.length === active.length && next.every((s, i) => s.url === active[i].url)) return;
  vault.obj.servers = [...next, ...archived];
  persistVault();
}

function reducedMotion() {
  return matchMedia("(prefers-reduced-motion: reduce)").matches;
}

// applyServers swaps in a new servers array (star/keyboard-move returns a fresh
// one), re-renders immediately (optimistic), then persists in the background.
function applyServers(next) {
  vault.obj.servers = next;
  showVault();
  persistVault();
}

async function persistVault(status = vaultStatus) {
  status("Saving…", "busy");
  try {
    await saveVault();
    status("Saved.", "ok");
  } catch (e) {
    status(e.message || "Couldn't save your changes.", "error");
  }
}

// ---- upgrade a space ----------------------------------------------------------

function upgradeStatus(msg, kind) {
  const el = $("upgrade-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// tierName maps a ledger tier key to its member-facing name; spaces upgraded
// under a tier that's since left the price book still get a badge.
function tierName(key) {
  const t = billingTiers.find((x) => x.key === key);
  return (t && t.name) || "Supporter";
}

// The picker's band + ≈ state. The band resets to base (or a deep link) per
// open; the currency override is session-only — nothing about the buyer is
// stored, matching the honor design (docs/pricing-bands.md).
let selectedBand = "base";
let approxCurrency = ""; // "" = follow the browser locale; "EUR" = hide ≈
let fxSnapshot = null; // {date, rates} once /api/fx answers; null before

// openUpgrade shows the plan picker for one space. The payment itself is
// Stripe's hosted page; this screen only chooses the plan and hands off.
// fromLink keeps the deep link's &tier= highlight; a manual open drops it.
function openUpgrade(s, fromLink) {
  if (!fromLink) tierLink = "";
  hideVault();
  $("upgrade").classList.remove("hidden");
  $("upgrade-name").textContent = labelOf(s);
  upgradeStatus("");
  if (bandLink) {
    selectedBand = bandLink;
    bandLink = "";
    history.replaceState(null, "", location.pathname + location.search);
  }
  // The ≈ rates: one fetch per page life, rendered in when they land. The
  // picker is complete without them — an absent estimate beats a wrong one.
  if (!fxSnapshot) {
    fxSnapshot = { date: "", rates: null };
    apiJSON("/api/fx")
      .then((b) => {
        fxSnapshot = { date: b.date || "", rates: b.rates || null };
        if (!$("upgrade").classList.contains("hidden")) renderUpgrade(s);
      })
      .catch(() => { /* no rates — the EUR stickers stand alone */ });
  }
  renderUpgrade(s);
}

// renderUpgrade paints the whole picker for the selected band: the band row
// (only when the price book actually offers bands), each tier at that band's
// price with its ≈ local figure, the honor line, and the +15% review promise.
function renderUpgrade(s) {
  const offered = bandsOffered(billingTiers);
  const banded = offered.length > 1;
  if (!offered.includes(selectedBand)) selectedBand = "base";

  const row = $("upgrade-bands");
  row.textContent = "";
  row.classList.toggle("hidden", !banded);
  if (banded) {
    for (const key of offered) {
      const chip = document.createElement("button");
      chip.type = "button";
      chip.className = "band-chip" + (key === selectedBand ? " selected" : "");
      chip.setAttribute("aria-pressed", key === selectedBand ? "true" : "false");
      chip.textContent = bandName(key);
      chip.addEventListener("click", () => {
        selectedBand = key;
        renderUpgrade(s);
      });
      row.append(chip);
    }
  }
  const note = $("upgrade-band-note");
  note.textContent = banded
    ? BANDS.find((b) => b.key === selectedBand).line + " Pick the price that's right for you — no questions asked."
    : "";

  const currency = approxCurrency || regionCurrency(navigator.language);
  const rates = fxSnapshot && fxSnapshot.rates;
  const box = $("upgrade-tiers");
  box.textContent = "";
  // The listing said this space isn't paid, but its region advertised no
  // tiers to sell (billing not configured there, or momentarily unreachable)
  // — say so plainly rather than leaving a silent gap where the plan
  // buttons belong (openUpgrade only gets here once ownership + free-tier
  // are already confirmed, so the sheet itself is warranted).
  if (!billingTiers.length) {
    upgradeStatus("Upgrading isn't available for this space right now.", "error");
    $("upgrade-fx").classList.add("hidden");
    $("upgrade-cap").textContent = "";
    return;
  }
  let anyApprox = false;
  for (const t of billingTiers) {
    const view = tierForBand(t, selectedBand);
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "tier-btn";
    const name = document.createElement("span");
    name.className = "tier-name";
    name.textContent = t.name;
    const price = document.createElement("span");
    price.className = "tier-price";
    // Business stickers are ex-VAT wherever they appear (docs/pricing-bands.md § VAT).
    price.textContent = view.label + (t.business ? " excl. VAT" : "");
    btn.append(name, price);
    const approx = currency === "EUR" ? "" : approxLocal(view.eur, currency, rates, navigator.language);
    if (approx) {
      anyApprox = true;
      const a = document.createElement("span");
      a.className = "tier-approx";
      a.textContent = approx;
      btn.append(a);
    }
    // A tier without the selected band sells at its standard price — said
    // plainly, never implied to be reduced.
    if (banded && !view.offered) {
      const std = document.createElement("span");
      std.className = "tier-band-std";
      std.textContent = "standard price";
      btn.append(std);
    }
    // The deep link's chosen tier (a shared link's &tier=): highlighted,
    // not auto-bought — checkout stays the user's tap.
    if (tierLink && tierLink === t.key) {
      btn.classList.add("selected");
      btn.setAttribute("aria-pressed", "true");
    }
    btn.addEventListener("click", () => startUpgrade(hostOf(s.url), t.key, view.band, box));
    box.append(btn);
  }

  // The ≈ attribution + currency override. Shown whenever rates exist and a
  // display currency is in play — including "EUR" (≈ hidden), or picking EUR
  // would make the override itself vanish with no way back. Euro-area locales
  // with no override see none of this: they're billed in their own currency.
  const fxNote = $("upgrade-fx");
  fxNote.textContent = "";
  const showFx = !!rates && !!currency;
  fxNote.classList.toggle("hidden", !showFx);
  if (showFx) {
    const span = document.createElement("span");
    span.textContent = anyApprox ? "Billed in euros — ≈ is an estimate in " : "Billed in euros — show ≈ in ";
    const sel = document.createElement("select");
    sel.className = "fx-currency";
    sel.setAttribute("aria-label", "Currency for the approximate figures");
    for (const c of [...Object.keys(rates), "EUR"].sort()) {
      const opt = document.createElement("option");
      opt.value = c;
      opt.textContent = c;
      if (c === currency) opt.selected = true;
      sel.append(opt);
    }
    sel.addEventListener("change", () => {
      approxCurrency = sel.value;
      renderUpgrade(s);
    });
    const tail = document.createElement("span");
    tail.textContent = anyApprox && fxSnapshot.date ? " at the ECB rate of " + fxSnapshot.date + "." : ".";
    fxNote.append(span, sel, tail);
  }

  // The +15% annual-review promise, in money (never a bare percent): the
  // first tier at the selected band is the concrete example.
  const cap = $("upgrade-cap");
  const first = billingTiers[0] && tierForBand(billingTiers[0], selectedBand);
  const example = first && first.eur ? capNote(first.eur, navigator.language) : "";
  cap.textContent = "Every price is reviewed once a year" +
    (example ? " — " + billingTiers[0].name + ": " + example : "") +
    ". Rises above 15% only ever happen with your explicit yes; decreases happen by themselves.";
}

function closeUpgrade() {
  $("upgrade").classList.add("hidden");
  showVault();
}

// startUpgrade begins the checkout round trip for the chosen plan + band:
// home mints a Stripe Checkout link (ownership enforced by the provisioner's
// ledger) and we follow it in the same tab — Stripe brings you back here with
// ?upgraded=<host> when it's done, and Cancel comes straight back too.
async function startUpgrade(host, tier, band, box) {
  for (const b of box.querySelectorAll("button")) b.disabled = true;
  upgradeStatus("Opening checkout…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host) + "/checkout", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ tier, band }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't start the upgrade (HTTP ${res.status}).`);
    if (!body.url) throw new Error("The checkout link didn't come back — try again.");
    location.href = body.url;
  } catch (e) {
    upgradeStatus(e.message || "Couldn't start the upgrade.", "error");
    for (const b of box.querySelectorAll("button")) b.disabled = false;
  }
}

// ---- keep (claim) a demo space --------------------------------------------------

function claimStatus(msg, kind) {
  const el = $("claim-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// consumeClaimLink honours a #claim=<host> deep link (the demo banner's "Keep
// this space") once signed in: opens the claim screen for that host. Cleared
// either way, so a stale fragment can't re-fire the screen on later renders.
// 🤖 consumeMakePhraseLink answers the space welcome's "Make a phrase" —
// once, and only where a phrase can be made (spaces open, saved). HOME
// decides, from its own truth (the space was told nothing): the card when
// this browser is the only way in and there's no phrase; otherwise the
// short "already covered" note pointing at Ways to unlock — never a plain
// make over an existing phrase (replacing has its own honest note there).
async function consumeMakePhraseLink() {
  if (!makePhraseLink || !canMakePhrase()) return false;
  makePhraseLink = false;
  try { sessionStorage.removeItem("home_make_phrase"); } catch { /* one-shot either way */ }
  await ensureAnchorsFresh();
  if (makePhraseAnswer({ serverHasPhrase: serverHasPhrase(), keys: vault.keys }) === "covered") {
    $("phrase-covered").classList.remove("hidden");
    $("phrase-covered-go").focus();
    return true;
  }
  startPhrase("make", "vault");
  return true;
}

function consumeClaimLink() {
  if (!claimLinkHost || !vault) return;
  const host = claimLinkHost;
  const name = claimLinkName;
  claimLinkHost = "";
  claimLinkName = "";
  history.replaceState(null, "", location.pathname + location.search);
  openClaim(host, name);
}

// openClaim shows the one-confirm claim screen. No pre-checks here — the
// provisioner's answers (quota, not-a-demo, expired) are member-facing and
// shown verbatim, so asking twice would only add a failure mode.
// 🤖 By name: the saved entry's (trusted) if this space is already on the
// list, else the banner's (display-only, never saved) — never the address.
function openClaim(host, linkName) {
  hideVault();
  $("claim").classList.remove("hidden");
  const saved = (vault.obj.servers || []).find((sv) => hostOf(sv.url).toLowerCase() === host);
  const name = (saved && spaceName(saved)) || linkName || "";
  $("claim-title").textContent = name ? "Keep " + name : "Keep your demo space";
  claimStatus("");
  const go = $("claim-go");
  go.hidden = false;
  go.disabled = false;
  go.onclick = () => doClaim(host, go);
  $("claim-open").classList.add("hidden");
}

function closeClaim() {
  $("claim").classList.add("hidden");
  showVault();
}

// doClaim is the real call: home relays to the provisioner (ownership
// transfer, quota, expiry guard), then the space folds into this account's
// encrypted list exactly like a create — sign-in always finds the way back.
async function doClaim(host, btn) {
  btn.disabled = true;
  claimStatus("Claiming your space…", "busy");
  try {
    const res = await fetch("/api/spaces/claim", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ host }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't claim this space (HTTP ${res.status}).`);
    const url = body.url || "https://" + host;
    // 🤖 Already on the list (e.g. saved from the space's own banner)? Keep
    // that entry WHOLE — its credentials, star and place. Otherwise an
    // address-only stub: the banner's name is display-only (anyone can craft
    // a #claim link), so it's never saved — enrolment brings the real one.
    if (!(vault.obj.servers || []).some((s) => s.url === url)) {
      vault.obj.servers = [...(vault.obj.servers || []), { url }];
    }
    vault.obj.removed = clearTombstone(vault.obj.removed, url); // a deliberate add wins
    try {
      await saveVault();
    } catch {
      // The claim stuck even if the vault save raced; the entry lands on the
      // next successful save.
    }
    provisioned = null; // the ledger now lists this space as this account's
    claimStatus("This space is yours now — the countdown is off, and it's saved to your list.", "ok");
    btn.hidden = true;
    const open = $("claim-open");
    open.href = url;
    open.classList.remove("hidden");
  } catch (e) {
    claimStatus(e.message || "Couldn't claim this space.", "error");
    btn.disabled = false;
  }
}

// openPortal hands off to Stripe's Billing Portal for one space — cancel,
// change card, invoices. Same-tab round trip; the portal's Return link comes
// back here.
async function openPortal(host, btn) {
  btn.disabled = true;
  vaultStatus("Opening your billing page…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host) + "/portal", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token },
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't open the billing page (HTTP ${res.status}).`);
    if (!body.url) throw new Error("The billing link didn't come back — try again.");
    location.href = body.url;
  } catch (e) {
    vaultStatus(e.message || "Couldn't open the billing page.", "error");
    btn.disabled = false;
  }
}

// ---- create a new space -------------------------------------------------------

// requestSpace is the real create call, fired by the fader the moment it snaps
// to eleven: POST /api/spaces (link-token auth) — it returns only once the
// server has confirmed the space is live and reachable, so the fader's build
// phase IS the wait — then fold the new space into the vault so sign-in always
// finds the way back. Throws a member-facing Error for the fader's error path.
async function requestSpace() {
  if (!vault) throw new Error("Sign in first — your new space is saved into your account.");
  // The proof-of-work gate, when this home server runs one: fetch a challenge
  // and grind it out right here, during the fader's build phase — the CPU
  // burn IS the "Hold on…" moment. bits 0 = no gate, nothing to solve.
  const proof = await solveCreateChallenge();
  // No name: a space is born nameless and Eleven asks inside it (the setup
  // conversation's "group" step), where the answer is a reply in a
  // conversation instead of a form field on the way in. Home learns the name
  // when the space's key is added to this account (the enrol payload's entry).
  const body = { ...(proof || {}) };
  if (spaceInvite) body.invite = spaceInvite.code; // the operator's space invite, for a first space
  const res = await fetch("/api/spaces", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const reply = await res.json().catch(() => ({}));
  if (!res.ok) {
    if (reply.error === "invite_invalid") dropSpaceInvite(); // its message says what to do
    // Structured errors carry a member-facing message (at capacity, the free
    // pool paused, an operator quota) — shown as-is. None of them is ever
    // "pay to create": every space is born free.
    throw new Error(reply.message || reply.error || `Couldn't create a space (HTTP ${res.status}).`);
  }
  const url = reply.url;
  vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
  // 🤖 An address-only stub: no name yet (it's born nameless), and never the
  // address standing in for one — the list shows "Unnamed space" until the
  // enrolment entry merges the real name over it.
  vault.obj.servers.push({ url });
  vault.obj.removed = clearTombstone(vault.obj.removed, url); // a deliberate add wins
  try {
    await saveVault();
  } catch {
    // The space exists even if the vault save raced — still confirm it; the
    // entry lands on the next successful save.
  }
  return { setupLink: reply.setup_link };
}

// ---- the pay-first claim (a drain) ----------------------------------------------

// The localStorage marker a pay-first checkout parked before leaving for
// Stripe: {session, at}. Nothing writes it any more (creating a space never
// takes payment now); it's still READ so a tab that closed on Stripe's page
// before that change finishes its create on the next visit. Remove with the
// claim landing once the drain is done (billing.go § pay-before-create).
const PENDING_CREATE_KEY = "lchat-pending-create";
const claimedSessions = new Set(); // auto-claim once per page life; Try again drives retries

function pendingCreateMarker() {
  try { return JSON.parse(localStorage.getItem(PENDING_CREATE_KEY) || "null"); } catch { return null; }
}
function clearPendingCreate() {
  try { localStorage.removeItem(PENDING_CREATE_KEY); } catch { /* nothing to clear */ }
}

// claimPaidCreate finishes a pay-first create: the provisioner verifies the
// session with Stripe and provisions on the spot, so the create screen's
// building beat is the honest wait. 402/404 mean the checkout never completed
// (cancelled, expired, or another account's) — drop the marker quietly and
// return to the list; the pending allocation prunes itself server-side.
async function claimPaidCreate(session, region) {
  hideVault();
  $("create").classList.remove("hidden");
  $("create-back").classList.add("hidden");
  $("create-pitch").classList.add("hidden");
  $("new-space-result").classList.add("hidden");
  $("create-building").classList.remove("hidden");
  try {
    const res = await fetch("/api/spaces/claim-create", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ session_id: session, region: region || "" }),
    });
    const reply = await res.json().catch(() => ({}));
    if (res.status === 402 || res.status === 404) {
      clearPendingCreate();
      $("create-building").classList.add("hidden");
      $("create").classList.add("hidden");
      showVault();
      return;
    }
    if (!res.ok) throw new Error(reply.message || reply.error || `Couldn't finish the setup (HTTP ${res.status}).`);
    const url = reply.url;
    vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== url);
    vault.obj.servers.push({ url }); // address-only stub — see requestSpace
    vault.obj.removed = clearTombstone(vault.obj.removed, url);
    try { await saveVault(); } catch { /* the space exists; the entry lands on the next save */ }
    clearPendingCreate();
    $("create-building").classList.add("hidden");
    showNewSpaceResult(reply.setup_link);
  } catch (e) {
    // Retriable (the provisioner said the payment is safe): keep the marker
    // and offer Try again right here.
    $("create-building").classList.add("hidden");
    const body = $("new-space-body");
    body.textContent = "";
    const msg = document.createElement("p");
    msg.className = "create-sub";
    msg.textContent = e.message || "The space couldn't be set up just now — your payment is safe.";
    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "secondary";
    retry.textContent = "Try again";
    retry.addEventListener("click", () => claimPaidCreate(session, region));
    body.append(msg, retry);
    $("create-back").classList.add("hidden");
    $("new-space-result").classList.remove("hidden");
  }
}

// solveCreateChallenge grinds the home server's hashcash challenge: find a
// nonce where SHA-256(challenge + ":" + nonce) clears the difficulty. Async
// digests yield to the event loop, so the fader's build animation keeps
// breathing while we work. null when the server runs no gate.
async function solveCreateChallenge() {
  const res = await fetch("/api/spaces/challenge", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token },
  });
  const c = await res.json().catch(() => ({}));
  if (!res.ok || !c.bits) return null;
  const enc = new TextEncoder();
  for (let n = 0; ; n++) {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(c.challenge + ":" + n)));
    if (leadingZeroBits(digest) >= c.bits) return { challenge: c.challenge, nonce: String(n) };
  }
}

// tryDemo: the no-account path (POST /api/demo/challenge → grind → POST
// /api/demo). The hashcash burn IS the wait, same trade as creation; every
// outcome lands inline in #status (never a toast) — the server's messages are
// member-facing (cooldown, demos-busy) and shown verbatim. On success we go
// straight into the fresh space's setup link, same-tab like the create flow.
async function tryDemo() {
  const btn = $("try-demo");
  btn.disabled = true;
  setStatus("Preparing your demo space — a few seconds of math keeps the bots away…", "busy");
  try {
    const res = await fetch("/api/demo/challenge", { method: "POST" });
    const c = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(c.message || "Demos aren't available right now.");
    const enc = new TextEncoder();
    let nonce = null;
    for (let n = 0; ; n++) {
      const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(c.challenge + ":" + n)));
      if (leadingZeroBits(digest) >= c.bits) { nonce = String(n); break; }
    }
    setStatus("Building your demo space…", "busy");
    const create = await fetch("/api/demo", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ challenge: c.challenge, nonce }),
    });
    const body = await create.json().catch(() => ({}));
    if (!create.ok) throw new Error(body.message || "Couldn't create a demo space right now.");
    location.href = body.setup_link;
  } catch (err) {
    setStatus(err.message, "error");
    btn.disabled = false;
  }
}
$("try-demo").addEventListener("click", tryDemo);

function leadingZeroBits(bytes) {
  let bits = 0;
  for (const b of bytes) {
    if (b === 0) { bits += 8; continue; }
    for (let mask = 128; mask; mask >>= 1) {
      if (b & mask) return bits;
      bits++;
    }
  }
  return bits;
}

// A checkmark for the single-serve confirmation (static, in-code SVG).
const CHECK_SVG =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 13l4 4L19 7"/></svg>';

// showNewSpaceResult fills the confirmation pane inside the create screen: a
// sealed check, the new space's name, and the one-time setup link (the admin
// flow — never the bare instance URL). The Done button is static in the markup.
function showNewSpaceResult(setupLink) {
  const body = $("new-space-body");
  body.textContent = "";

  const check = document.createElement("div");
  check.className = "ok-check";
  check.innerHTML = CHECK_SVG;

  const title = document.createElement("p");
  title.className = "created-name";
  title.textContent = "Your space is ready";
  // 🤖 No address line: a new space has no name yet (Eleven asks for one in
  // the setup conversation), and its sqid address means nothing to a person.
  body.append(check, title);

  if (setupLink) {
    const a = document.createElement("a");
    a.className = "btn-link";
    // ?src=home tells the space's setup flow this person already holds an
    // Eleven sign-in, so its key step says "add to your passkey" instead of
    // pitching passkeys from scratch. Query param, not fragment: the secret
    // stays alone in the fragment. (Query never carries anything sensitive.)
    a.href = setupLink.replace("/join/setup#", "/join/setup?src=home#");
    // Same tab, not a new one: setting up a space is where you're headed next,
    // and you'll come back here (to your list) once it's done — no reason to
    // strand this page behind a second tab.
    a.textContent = "Set up your space →";
    const note = document.createElement("p");
    note.className = "sub";
    note.style.marginTop = "12px";
    note.textContent = "This one-time link is only for you.";
    body.append(a, note);
  } else {
    // No setup link (mint failed) — deliberately not the bare instance URL, which
    // lands on a signed-out card rather than the admin flow.
    const note = document.createElement("p");
    note.className = "sub";
    note.textContent = "The setup link couldn't be created just now — head back and create again.";
    body.append(note);
  }

  $("create-back").classList.add("hidden"); // the confirmation's Done is the way out
  $("new-space-result").classList.remove("hidden");
}

// ---- create-screen navigation -------------------------------------------------

// The fader mounts once (it builds its scale + meter into the DOM) and is
// reset/started per visit; stop() parks its loop and clears the stage canvas.
let fader = null;
function ensureFader() {
  if (fader) return fader;
  fader = mountFader({
    fader: $("fader"),
    meter: $("fader-meter"),
    shakeEl: document.querySelector("main.card"),
    canvas: $("stage-dust"),
    pitch: $("create-pitch"),
    building: $("create-building"),
    // The back link hides the moment the snap fires — the create is in flight
    // and can't be cancelled; error/ready each restore a way out.
    onEleven: () => {
      $("create-back").classList.add("hidden");
      return requestSpace();
    },
    onReady: (r) => {
      showNewSpaceResult(r.setupLink);
      // 🤖 A space invite's create goes straight on into setting the space
      // up, after the "ready" beat — the one-time setup link is never left
      // sitting on a screen to be lost (review P0-2).
      if (spaceInvite && r.setupLink) {
        dropSpaceInvite();
        setTimeout(() => location.assign(r.setupLink.replace("/join/setup#", "/join/setup?src=home#")), 1200);
      }
    },
    // Every failure is a plain inline error with a way back — never a plan
    // screen: creating a space is never gated on paying. (Plans come up at
    // the END of Eleven's setup conversation, inside the new space.)
    onError: (err) => {
      $("create-back").classList.remove("hidden");
      spaceStatus((err && err.message) || String(err), "error");
    },
  });
  return fader;
}

// openCreate opens the create: the slider, and nothing before it. Nothing is
// asked on the way in — not a name (Eleven asks inside the space), not a plan
// (every space is born free, and Eleven talks the paid plans through at the
// end of its setup conversation) — so the fastest path from "I want a space"
// to having one is a single gesture.
function openCreate() {
  clearUndo();
  hideVault();
  openCreateFader();
}

// openCreateFader opens the goes-to-eleven slider — the create's one commit.
function openCreateFader() {
  $("new-space-result").classList.add("hidden");
  $("create-back").classList.remove("hidden");
  spaceStatus("");
  $("create").classList.remove("hidden");
  const f = ensureFader();
  f.reset();
  f.start();
}

function closeCreate() {
  fader?.stop();
  $("create").classList.add("hidden");
  showVault(); // reveals the list again, now including any newly created space
}

// ---- archive: list, unarchive, permanent delete --------------------------------

// archiving is the entry currently in the stern delete step of the archive.
let archiving = null;
// The last-admin guard: before letting someone drop the only saved copy of a
// space's ONLY admin key, ask the space itself (checkSoleAdmin). While
// sternSoleAdmin is set, "Delete your access" stays off; sternDestroyable
// (provisioner ownership confirmed) picks which way the note points instead.
let sternSoleAdmin = false;
let sternDestroyable = false;
// sternShell: the provisioner's ledger says this owned space was never set up
// and holds only its pre-seeded admin — an unusable shell nobody can enter.
// Deleting access to one strands a running, unreachable space, so destroy is promoted
// to the only action. Server truth (the meter sweep records claimed-ness), so
// it works exactly where checkSoleAdmin can't: entries with no credentials.
let sternShell = false;
// sternPaid: the ledger says this space has a live subscription — destroying
// it also cancels that subscription (the provisioner enforces it), and the
// ceremony copy must say so.
let sternPaid = false;
// 🤖 sternHost: the open space's address — the provisioner's key for a destroy,
// held here rather than read back off the page (it's no longer shown).
// sternArm: what the person types to arm the delete (its name, or "delete").
let sternHost = "";
let sternArm = "delete";

// openArchive shows the archive screen (the archived-spaces list).
function openArchive() {
  clearUndo();
  archiving = null;
  hideVault();
  $("archive-stern").classList.add("hidden");
  $("archive-checking").classList.add("hidden");
  $("archive-main").classList.remove("hidden");
  $("archive").classList.remove("hidden");
  archiveStatus("");
  renderArchiveList();
}

function closeArchive() {
  archiving = null;
  $("archive").classList.add("hidden");
  showVault();
}

// closeArchiveStern steps back from the delete step to the archive list.
function closeArchiveStern() {
  archiving = null;
  $("archive-stern").classList.add("hidden");
  $("archive-checking").classList.add("hidden");
  $("archive-main").classList.remove("hidden");
  archiveStatus("");
}

function renderArchiveList() {
  const box = $("archive-list");
  box.textContent = "";
  const { archived } = partitionArchived(vault.obj.servers || []);
  if (!archived.length) {
    box.append(emptyLine("Nothing archived."));
    return;
  }
  const ul = document.createElement("ul");
  ul.className = "servers archived";
  for (const s of archived) ul.append(archiveRow(s));
  box.append(ul);
}

function archiveRow(s) {
  const li = document.createElement("li");
  li.dataset.url = s.url;

  const main = document.createElement("div");
  main.className = "srv-main";
  const name = document.createElement("span"); // plain text — archived spaces stay quiet
  name.className = "name";
  name.textContent = labelOf(s);
  main.append(name);
  const twin = twinDetail(s); // the address only to tell twins apart (see serverRow)
  if (twin) main.append(detailLine(twin));

  const unarch = document.createElement("button");
  unarch.type = "button";
  unarch.className = "pill";
  unarch.textContent = "Unarchive";
  unarch.addEventListener("click", () => unarchiveSpace(s));

  const del = document.createElement("button");
  del.type = "button";
  del.className = "pill danger-ink";
  del.textContent = "Delete…";
  del.addEventListener("click", () => openArchiveDelete(s));

  li.append(main, unarch, del);
  return li;
}

// unarchiveSpace moves the entry back to the active list.
function unarchiveSpace(s) {
  vault.obj.servers = setArchived(vault.obj.servers, s.url, false);
  if (!partitionArchived(vault.obj.servers).archived.length) {
    closeArchive();  // archive is empty now — the space is back on the list
    persistVault();
    return;
  }
  renderArchiveList();
  persistVault(archiveStatus);
}

// The stern step assembles BEFORE it shows: both checks (ownership → destroy
// zone, last-admin → hold) run first, so pieces never pop into a visible panel.
// A fast answer shows no loader at all; past STERN_LOADER_DELAY_MS the spinner
// appears, and at STERN_CHECK_CAP_MS we reveal with whatever has settled — a
// straggler still applies live (rare, and correctness beats stillness).
const STERN_LOADER_DELAY_MS = 150;
const STERN_CHECK_CAP_MS = 2500;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// openArchiveDelete opens the stern permanent-delete step for one archived space.
// "Delete your access" (drop the saved entry) is offered unless the space reports
// this is its ONLY admin key (checkSoleAdmin); for a space THIS account created,
// the deeper "destroy for everyone" is revealed too (ownership checked against
// the provisioner ledger; the server re-enforces it on delete).
async function openArchiveDelete(s) {
  archiving = s;
  sternSoleAdmin = false;
  sternDestroyable = false;
  sternShell = false;
  sternPaid = false;
  const host = hostOf(s.url);
  sternHost = host; // the provisioner's key for destroy — never shown
  sternArm = deleteArmPhrase(s);
  $("stern-name").textContent = labelOf(s);
  // A twin's address beside its name, so it's clear WHICH "Unnamed space" goes.
  const twin = twinDetail(s);
  $("stern-detail").textContent = twin ? " (" + twin + ")" : "";
  $("stern-detail").classList.toggle("hidden", !twin);
  $("delete-arm").value = "";
  $("delete-arm").placeholder = sternArm;
  $("delete-arm").setAttribute("aria-label", sternArm === "delete"
    ? "Type delete to confirm" : "Type the space's name to confirm");
  $("delete-access").disabled = true;
  $("sole-admin-note").classList.add("hidden");
  $("destroy-zone").classList.add("hidden");
  $("destroy-forever").disabled = true;
  $("archive-main").classList.add("hidden");
  $("archive-stern").classList.add("hidden");
  $("archive-checking").classList.add("hidden");
  archiveStatus("");

  const checks = Promise.allSettled([checkOwnership(s, host), checkSoleAdmin(s)]);
  const fast = await Promise.race([checks.then(() => true), sleep(STERN_LOADER_DELAY_MS).then(() => false)]);
  if (archiving !== s) return; // backed out mid-check
  if (!fast) {
    $("archive-checking").classList.remove("hidden");
    await Promise.race([checks, sleep(STERN_CHECK_CAP_MS)]);
    if (archiving !== s) return;
    $("archive-checking").classList.add("hidden");
  }
  updateSternHold();
  $("archive-stern").classList.remove("hidden");
}

// checkOwnership learns whether THIS account created the space (the provisioner
// ledger), which puts "destroy for everyone" on the table. Rendering happens in
// updateSternHold — this only sets the flag, so it composes with the pre-reveal
// assembly above and still applies live if it straggles past the cap.
function checkOwnership(s, host) {
  if (!spacesEnabled) return Promise.resolve();
  return apiJSON("/api/spaces", { headers: { Authorization: "Bearer " + state.token } })
    .then((r) => {
      const row = (r.spaces || []).find((sp) => sp.host === host);
      if (row && archiving === s) {
        sternDestroyable = true;
        sternPaid = row.entitlement === "paid";
        // An owned space the ledger has SEEN (a sweep ran) but that was never
        // set up and never joined is an unusable shell — and when the entry
        // carries no credentials (never enrolled), no live check could ever
        // say otherwise. Promote destroy; deleting access would only strand
        // a running space nobody can reach.
        const token = s.credentials && s.credentials.token;
        sternShell = !token && !row.setup_complete && (row.members || 1) <= 1 && !!row.metered_at;
        prefetchLogin(); // the destroy ceremony needs fresh options (Safari gesture rule)
        updateSternHold();
      }
    })
    .catch(() => { /* can't confirm ownership — don't offer the destroy */ });
}

// checkSoleAdmin asks the space itself — with the saved session token, straight
// from the browser so this server stays blind to which spaces the user holds —
// whether this key is its ONLY admin key (instances answer CORS for exactly this
// origin on /api/me). Fails OPEN: an unreachable space or an older build without
// the field must never make its entry undeletable, so the hold only ever engages
// on a positive answer.
function checkSoleAdmin(s) {
  const token = s.credentials && s.credentials.token;
  if (!token) return Promise.resolve();
  let url;
  try { url = new URL("/api/me?token=" + encodeURIComponent(token), s.url); } catch { return Promise.resolve(); }
  return fetch(url, { signal: AbortSignal.timeout(8000) })
    .then((r) => (r.ok ? r.json() : null))
    .then((me) => {
      if (soleAdminHold(me) && archiving === s) {
        sternSoleAdmin = true;
        updateSternHold();
      }
    })
    .catch(() => { /* no answer — no hold */ });
}

// updateSternHold renders what the checks learned: the destroy zone when this
// account owns the space, and the last-admin hold — "Delete your access" goes
// (and stays) off. When BOTH hold (last admin of a space this account created),
// destroying is the only real action left, so it isn't offered as a footnote
// link under a dead button: the whole step flips to the destroy framing —
// title, copy, and the destroy button promoted to the primary slot. Rendering
// is declarative from the two flags, so straggling checks re-render cleanly.
function updateSternHold() {
  const destroyOnly = (sternSoleAdmin || sternShell) && sternDestroyable;
  $("stern-title").textContent = destroyOnly ? "Destroy this space?" : "Delete your access?";
  $("stern-intro").classList.toggle("hidden", destroyOnly);
  $("delete-access").classList.toggle("hidden", destroyOnly);
  $("destroy-zone").classList.toggle("hidden", !sternDestroyable);
  $("destroy-zone").classList.toggle("primary", destroyOnly);
  $("destroy-note").classList.toggle("hidden", destroyOnly);
  const destroy = $("destroy-forever");
  destroy.className = destroyOnly ? "btn-danger" : "linkish danger-link";
  destroy.textContent = destroyOnly ? "Destroy the space for everyone" : "Destroy the space for everyone…";
  $("destroy-paid").classList.toggle("hidden", !sternPaid);
  const note = $("sole-admin-note");
  // The subscription line rides every destroy framing for a paid space — the
  // one thing a payer needs to hear before the button.
  const paidLine = sternPaid ? ["Its subscription is cancelled with it — no further charges. "] : [];
  if (!sternSoleAdmin && !sternShell) { note.classList.add("hidden"); return; }
  if (sternShell) {
    const host = Object.assign(document.createElement("b"), { textContent: labelOf(archiving) });
    const noUndo = Object.assign(document.createElement("b"), { textContent: "This cannot be undone." });
    note.replaceChildren(
      host, " was never set up — it has no members and no way in, but it's still ",
      "running. Destroying it removes it. ", ...paidLine, noUndo,
    );
  } else if (destroyOnly) {
    const host = Object.assign(document.createElement("b"), { textContent: labelOf(archiving) });
    const noUndo = Object.assign(document.createElement("b"), { textContent: "This cannot be undone." });
    note.replaceChildren(
      "This is the only admin key for ", host, " — deleting just your access would ",
      "leave the space running with no admin, forever. You created it, so you can ",
      "destroy the space for everyone instead: every message, photo, and member in it. ",
      ...paidLine, noUndo,
    );
  } else {
    note.textContent =
      "This is the space's only admin key. Deleting it would leave the space " +
      "running with no admin, forever. Make another member an admin first, then " +
      "come back to delete your access.";
  }
  note.classList.remove("hidden");
  $("delete-access").disabled = true;
}

// After a delete/destroy empties the entry, return to wherever makes sense: the
// archive list if anything's left, else the main list.
function afterDelete(okMsg) {
  archiving = null;
  if (partitionArchived(vault.obj.servers).archived.length) {
    closeArchiveStern();
    renderArchiveList();
    archiveStatus(okMsg, "ok");
  } else {
    closeArchive();
    vaultStatus(okMsg, "ok");
  }
}

// deleteAccess drops the saved entry from the vault — permanently. The space
// keeps running for everyone else; this only removes THIS account's saved way
// back in (the strongly-worded warning makes that consequence explicit).
async function deleteAccess() {
  if (!archiving || sternSoleAdmin) return; // the last-admin hold — see updateSternHold
  const s = archiving;
  vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== s.url);
  // The tombstone makes the removal STICK: signed-in devices drop their copy
  // and stop re-pushing it, instead of resurrecting the entry on next sync.
  vault.obj.removed = addTombstone(vault.obj.removed, s.url, Date.now());
  archiveStatus("Deleting…", "busy");
  try {
    await saveVault();
    afterDelete("Removed from your account.");
  } catch (e) {
    archiveStatus(e.message || "Couldn't save the change.", "error");
  }
}

// destroyForEveryone is the owner-only deeper action: a FRESH passkey ceremony
// (a link token alone can never destroy a space) then DELETE against the
// provisioner, which re-checks ownership against its ledger.
async function destroyForEveryone() {
  if (!archiving) return;
  const s = archiving;
  const host = sternHost;
  const btn = $("destroy-forever");
  btn.disabled = true;
  archiveStatus("Confirm it’s you…", "busy");
  let proof;
  try {
    ({ proof } = await runLogin(loginBegin));
    noteProof(proof); // fills the confirm-step pocket (Sign-in options)
  } catch (e) {
    prefetchLogin();
    archiveStatus(friendlyCeremonyError(e, "signin").message, "error");
    btn.disabled = false;
    return;
  }
  archiveStatus("Destroying the space…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host), {
      method: "DELETE",
      headers: { "X-Ceremony-Proof": proof },
    });
    const body = await res.json().catch(() => ({}));
    // 404 = not in the ledger (already gone / not yours) — treat "already gone"
    // as done; the list entry goes either way.
    if (!res.ok && res.status !== 404) {
      throw new Error(body.message || body.error || `Couldn't delete (HTTP ${res.status}).`);
    }
    vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== s.url);
    vault.obj.removed = addTombstone(vault.obj.removed, s.url, Date.now());
    try { await saveVault(); } catch { /* the space is gone; the entry retries next save */ }
    afterDelete("Space destroyed.");
  } catch (e) {
    archiveStatus(e.message || String(e), "error");
    btn.disabled = false;
  }
}

// ---- wiring -------------------------------------------------------------------

const onSignInError = (err) => {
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
};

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
$("join-more-btn").addEventListener("pointerdown", () => { joinMenuPointerOpen = true; });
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
  joinProfile = { name, note: cleanNote($("join-note-input").value) };
  $("join-name-go").disabled = true;
  if (consumeJoinReturn({ anon: joinNameAnon })) return;
  // The hour-long return lapsed while they typed: say so, don't go dead.
  joinProfile = null;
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
  passkeyFlavour = "signin";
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
  pendingIntent = null; // backing out cancels the parked change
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
  combine = null; // cancel leaves both accounts untouched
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
$("archive-back").addEventListener("click", closeArchive);
$("upgrade-back").addEventListener("click", closeUpgrade);
$("claim-back").addEventListener("click", closeClaim);
$("archive-cancel").addEventListener("click", closeArchiveStern);
$("delete-access").addEventListener("click", deleteAccess);
$("destroy-forever").addEventListener("click", destroyForEveryone);
// The typed name (or "delete", for a space without a typeable one) arms both
// delete actions — matched forgivingly (serverlist.js deleteArmMatches). The
// last-admin hold outranks arming for "Delete your access" (destroy is the
// sanctioned path, so it still arms).
$("delete-arm").addEventListener("input", () => {
  const armed = deleteArmMatches($("delete-arm").value, sternArm);
  $("delete-access").disabled = !armed || sternSoleAdmin;
  $("destroy-forever").disabled = !armed;
});
// Live fuzzy filter: re-render the (unlocked) list on each keystroke. The input
// lives outside #spaces, so re-rendering the lists never steals its focus.
$("space-search").addEventListener("input", () => { if (vault) showVault(); });

// Learn whether this home server offers self-serve space creation, and reveal
// the + on the list if it does (and we're already signed in — session rehydrate).
apiJSON("/api/features")
  .then((f) => {
    spacesEnabled = !!f.spaces;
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
        dekKey = await importDEK(state.dek);
        const opened = await openBlob(got.bytes, dekKey);
        vault = { obj: opened.obj, keys: opened.keys, version: got.version };
        setStatus("");
        showVault();
        // 🤖 A session from before device keys (or one whose wrap was
        // removed) gets this browser's wrap back, quietly.
        ensureDeviceWrap().then(showVaultIfVisible).catch(() => {});
      } else {
        // A fresh, still-unsaved vault reloaded: the tab kept its DEK and
        // the pending wraps (stashPendingKeys) — pick up where it was.
        dekKey = await importDEK(state.dek);
        let keys = {};
        keys = pendingKeysFor(sessionStorage, state.dek) || {};
        vault = { obj: { v: 1, servers: [] }, keys, version: "0" };
        device = device || await loadDevice();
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
