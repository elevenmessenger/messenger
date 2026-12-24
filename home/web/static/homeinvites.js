// 🤖 homeinvites.js: sign-in-first invites on the home page, split out of
// home.js (docs/home-modules.md, slice 9). A space's invite link lands on
// the signed-out card before anything is claimed; this module dresses that
// card ("Join <name>"), runs its "…" menu and steps (continue without
// signing in, sign in somewhere else, another tab's invite, the name step),
// the key step a join needs, and the trip back to the space
// (consumeJoinReturn), which every way back passes through.
//
// Eager: an invite's card paints from here on a cold load.
// Moved verbatim from home.js; only `export`, `verbs.` and the setter are new.
import { kekFromPRF, wrapDEK } from "/static/crypto.js";
import { deviceEntryOf, unlockCount } from "/static/devicekey.js";
import { apiJSON, runRegister } from "/static/backup-core.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import {
  takeJoinReturn, peekJoinReturn, lapsedJoinLine, joinSwitched, JOIN_EMAIL_KEY, withReturnMarks,
  validAltHome, forwardJoinURL, joinWhereLine, JOIN_RETURN_KEY, cleanNote, cleanPersonName,
  joinReturnStatus,
} from "/static/joinreturn.js";
import { PENDING_KEYS_KEY, pendingKeysRecord } from "/static/sessionreuse.js";
import { hasPhraseEntry } from "/static/phrase.js";
import {
  state, joinSeenHere, JOIN_TAB_KEY, joinStores, vault, dekKey, device, joinDeclined, lapsedJoin,
  paintedJoinURL, joinProfile, setJoinDeclined, setLapsedJoin, setPaintedJoinURL, setJoinNameAnon,
  loginBegin, joinNameAnon, setJoinProfile,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { resetEmailDoor, resetOtherWays, showSealedVault, signIn } from "/static/homedoors.js";
import { freshProof, noteProof } from "/static/homemethods.js";
import { ndSet, startApproval } from "/static/homedevices.js";
import { openSealedPhrase, paintSealedOptions, passkeyTried, sealedInfo } from "/static/homephrase.js";

const $ = (id) => document.getElementById(id);

// ---- 🤖 sign-in-first invites --------------------------------------------------
//
// A space's invite link lands here (#joinret=…) BEFORE anything is claimed:
// docs/onboarding-and-home-server.md § Sign-in-first invites. The card keeps
// its one-door rule (last-used, else the platform's own account) under a
// "Join <name>" heading, and a "…" menu holds the two ways that aren't
// signing in here. Once signed in, the key step (ensureVaultKeyForJoin) runs
// where it's needed, then consumeJoinReturn heads back to the space.

// ---- the pending join and the trip back ------------------------------------

export function joinContext() {
  if (!joinSeenHere || joinDeclined) return null; // see joinSeenHere
  return peekJoinReturn(joinStores(), Date.now());
}
export function joinReturnURL() {
  const c = joinContext();
  return c ? c.url : "";
}
// joinSwitchPending: the shared stash now names a different invite than the
// one this tab is joining (null when it doesn't).
function joinSwitchPending() {
  const c = joinContext();
  return c && joinSwitched(paintedJoinURL, c.url) ? c : null;
}
// takeJoinHere consumes the pending join and this tab's bindings to it.
export function takeJoinHere() {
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
export function consumeJoinReturn({ anon = false, app = false } = {}) {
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
  if (taken.lapsed) setLapsedJoin(taken.lapsed);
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


// renderJoinCard dresses the signed-out card for a pending join. The name and
// photo are untrusted (anyone can craft the link): textContent and a
// validated data: URI only.
// 🤖 The space goes by its NAME and photo here, never its address (Paul,
// 2026-11-05). The anti-spoofing guard that used to be an always-on host line
// is now joinWhereLine: silent for an Eleven-hosted space (every page there is
// Eleven's own, so the sqid address told a person nothing), one quiet line for
// a custom-domain or self-hosted space — the case where a crafted name could
// front a page Eleven doesn't vouch for, and the address is worth a glance.
export function renderJoinCard() {
  const c = joinContext();
  if (!c) return;
  if (joinSwitched(paintedJoinURL, c.url)) { showJoinSwitch(c); return; } // ask first
  if (!paintedJoinURL) setPaintedJoinURL(c.url);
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
export function hideJoinSteps() {
  for (const id of JOIN_STEPS) $(id).classList.add("hidden");
}
export function openJoinStep(stepId, titleId) {
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  hideJoinSteps();
  verbs.setStatus("");
  $(stepId).classList.remove("hidden");
  $(titleId).focus();
}
export function closeJoinStep(stepId) {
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
export function setJoinMenuPointerOpen(v) { joinMenuPointerOpen = v; }
export function joinMenuOpen() {
  return !$("join-more-menu").classList.contains("hidden");
}
export function openJoinMenu() {
  $("join-more-menu").classList.toggle("pointer-open", joinMenuPointerOpen);
  joinMenuPointerOpen = false;
  $("join-more-menu").classList.remove("hidden");
  $("join-more-btn").setAttribute("aria-expanded", "true");
  $("join-anon").focus();
  addEventListener("pointerdown", joinMenuOutside, true);
  addEventListener("keydown", joinMenuKey, true);
}
export function closeJoinMenu(refocus) {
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
export function goSignInElsewhere(e) {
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
export function ensureVaultKeyForJoin(mode) {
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
  verbs.hideVault();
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
    if (!loginBegin) verbs.prefetchLogin();
    paintJoinUnlockOptions(name, ceremonyOK);
  }
  $("join-key-phrase").classList.add("hidden");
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
  setJoinNameAnon(anon);
  const c = joinContext() || {};
  renderJoinCard();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  verbs.hideVault();
  hideJoinSteps();
  verbs.setStatus("");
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
export function joinLapsedLine() {
  const line = lapsedJoinLine(lapsedJoin ? lapsedJoin.name : "");
  setLapsedJoin(null); // said once
  return line;
}
export function joinLapsed() {
  const line = joinLapsedLine(); // before showVault, which would say it too
  hideJoinSteps();
  document.querySelector("main.card").classList.remove("joining");
  $("join-head").classList.add("hidden");
  if (vault) verbs.showVault(); else showSealedVault();
  verbs.setStatus(line, "error");
}

// 🤖 joinTakenElsewhere: another home tab (typically the email's magic link)
// finished signing in and took the pending join back to the space. This
// tab's join card would otherwise sit there inviting a second sign-in that
// can no longer finish anything — say where the person went instead.
export function joinTakenElsewhere() {
  if (!document.querySelector("main.card").classList.contains("joining")) return;
  if (state.token) return; // signed in here: this tab's own render decides
  hideJoinSteps();
  document.querySelector("main.card").classList.remove("joining");
  $("join-head").classList.add("hidden");
  verbs.setStatus("You carried on joining in another tab. You can close this one.", "ok");
}

// 🤖 showJoinSwitch: the shared stash now names a different invite than the
// one this tab set out to join (another tab opened it). Following it would
// send someone who thinks they're joining A into B — so ask, inline. The
// name is untrusted (link-supplied): textContent only.
let joinSwitchCtx = null;
export function showJoinSwitch(ctx) {
  joinSwitchCtx = ctx;
  hideJoinSteps();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  resetEmailDoor();
  resetOtherWays();
  if (state.token) verbs.hideVault();
  verbs.setStatus("");
  const name = ctx.name || "another space";
  $("join-switch-note").textContent = "Another invite was opened in another tab, to join " + name +
    ". Join " + name + " instead?";
  $("join-switch-go").textContent = ctx.name ? "Join " + ctx.name : "Join that space";
  $("join-switch-step").classList.remove("hidden");
  $("join-switch-title").focus();
}
// Yes: this tab now joins the new invite — onwards (signed in) or back to
// the card for it (not yet signed in, which keeps the door choice theirs).
export function acceptJoinSwitch() {
  const ctx = joinSwitchCtx;
  joinSwitchCtx = null;
  $("join-switch-step").classList.add("hidden");
  if (!ctx) return;
  setPaintedJoinURL(ctx.url);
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
export function declineJoinSwitch() {
  joinSwitchCtx = null;
  setJoinDeclined(true);
  try { sessionStorage.removeItem(JOIN_TAB_KEY); } catch { /* storage denied */ }
  $("join-switch-step").classList.add("hidden");
  document.querySelector("main.card").classList.remove("joining");
  $("join-head").classList.add("hidden");
  if (state.token) {
    if (vault) verbs.showVault(); else showSealedVault();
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
    await verbs.startFreshVault(async (dek) => ({ [reg.credId]: await wrapDEK(dek, kek) }));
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

// 🤖 paintJoinUnlockOptions: the join's unlock offers what this account
// actually has, like the sealed card (paintSealedOptions). "Unlock" runs a
// passkey prompt, so an account with no passkey wrap mustn't see it as the
// lead; a phrase, when there is one, is offered right here. Nor does one whose
// passkey was just tried and didn't open them: it's in the sheet behind
// "Unlock from another device". Until the listing lands, the step shows as it
// always did.
async function paintJoinUnlockOptions(name, ceremonyOK) {
  await paintSealedOptions();
  if ($("join-key-step").classList.contains("hidden") || $("join-key-approve").classList.contains("hidden")) return;
  const passkey = ceremonyOK && sealedInfo.passkey !== false && passkeyTried() !== "wrongKey";
  $("join-key-go").classList.toggle("hidden", !passkey);
  $("join-key-phrase").classList.toggle("hidden", !sealedInfo.phrase);
  $("join-key-note").textContent = "Unlock your spaces on this device to finish joining " + name + ". " +
    (passkey ? "Approve it from a device you already use, or confirm it’s you here."
      : sealedInfo.phrase ? "Approve it from a device you already use, or use your phrase."
        : "Approve it from a device you already use.");
}

// unlockForJoin: the "unlock" half — the ordinary sign-in ceremony, which on
// success renders the vault and so heads back (showVault → consumeJoinReturn).
async function unlockForJoin() {
  $("join-key-go").disabled = true;
  try {
    await signIn();
  } catch (e) {
    verbs.onSignInError(e);
  } finally {
    $("join-key-go").disabled = false;
  }
}

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  // 🤖 Sign-in-first invites: the "…" menu, its two steps, and the key step.
  $("join-more-btn").addEventListener("pointerdown", () => { setJoinMenuPointerOpen(true); });
  $("join-more-btn").addEventListener("click", () => {
    if (joinMenuOpen()) closeJoinMenu(true); else openJoinMenu();
  });
  $("join-in-app").addEventListener("click", () => {
    if (consumeJoinReturn({ app: true })) return;
    verbs.setStatus(joinLapsedLine(), "error");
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
    verbs.setStatus(joinLapsedLine(), "error");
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
    if (joinNameAnon) verbs.setStatus(joinLapsedLine(), "error");
    else joinLapsed();
  });
  $("join-key-skip").addEventListener("click", () => {
    $("join-key-go").disabled = true;
    $("join-key-skip").disabled = true;
    // No key — the space claims and Eleven offers the save later.
    if (!consumeJoinReturn()) joinLapsed();
  });
  // From the join's key step: the sealed view's approve flow, in place of the
  // step; an approval lands in showVault → back to the space.
  // forApproval keeps showSealedVault from bouncing back to this step.
  $("join-key-phrase").addEventListener("click", () => {
    showSealedVault({ forApproval: true });
    openSealedPhrase();
  });
  $("join-key-approve").addEventListener("click", () => {
    showSealedVault({ forApproval: true });
    startApproval().catch(() => ndSet({ type: "failed" }));
  });
}
