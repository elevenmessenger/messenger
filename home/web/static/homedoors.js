// 🤖 homedoors.js: the signed-out doors on the home page, split out of
// home.js (docs/home-modules.md, slice 8). Every sign-in method is a door
// into the same anonymous account: the card algorithm picks the one door to
// show (the last-used, else the platform default), with "Other ways to sign
// in" opening the all-ways step. This module holds signing in and its shared
// busy state, the card, "Create your sign-in", the Apple and email anchors,
// the OIDC web doors (Google, Microsoft, GitHub), and the all-ways step,
// plus the landing helpers every door ends in (markSignedIn,
// showSealedVault). The door table itself (DOORS, OIDC_WEB) is in
// homestate.js.
//
// Eager: the signed-out card paints from here on every cold load.
import { importDEK, kekFromPRF, openBlob, unpackBlob, unwrapDEK, wrapDEK } from "/static/crypto.js";
import { apiJSON, fetchBlob, runLogin, runRegister } from "/static/backup-core.js";
import { JOIN_EMAIL_KEY, stashJoinEmail } from "/static/joinreturn.js";
import { finishHomeLoader } from "/static/bootscene.js";
import {
  dekKey, DOORS, joinDeclined, joinSeenHere, lapsedJoin, loginBegin, OIDC_WEB, registerBegin,
  setCombine, setDekKey, setLapsedJoin, setRegisterBegin, setVault, state, vault,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { paintNewDevice } from "/static/homedevices.js";
import { passkeyUsed } from "/static/homepasskeyentry.js";
import { composePhraseDoor, notePasskeyTried, paintSealedOptions, resetPhraseStep } from "/static/homephrase.js";
import {
  dropProof, freshProof, methodsStatus, noteProof, openMethods, parseIntentToken, PROOF_TTL_MS,
  runIntent,
} from "/static/homemethods.js";
import { openCombineStep, showCombineOffer } from "/static/homecombine.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";

const $ = (id) => document.getElementById(id);

// ---- sign in ------------------------------------------------------------------

// All the doors disable together while any of them is mid-flight — a second
// WebAuthn request would only cancel the sheet that's already up, and a second
// door mid-code-round-trip only confuses. The passkey controls additionally
// stay off in a browser with no WebAuthn (the Apple/email doors still work).
export function setSignedOutBusy(busy) {
  for (const id of ["apple-signin", "google-signin", "microsoft-signin", "github-signin",
    "email-signin", "email-send", "email-verify", "other-ways", "otherways-apple",
    "otherways-google", "otherways-microsoft", "otherways-github", "otherways-email", "otherways-phrase", "locked-go"]) $(id).disabled = busy;
  for (const id of ["signin", "create-passkey", "otherways-passkey"]) {
    $(id).disabled = busy || !window.PublicKeyCredential;
  }
}

// markSignedIn records which method last signed in on this browser — this is
// deliberately the #1112 last-used marker ("passkey" | "email" | "apple").
// localStorage on purpose: it outlives the session-only tab state, and
// sign-out leaves it — a returning person is still returning. Its absence is
// also what lets the newcomers-only demo card show, so marking retires the
// card on the spot.
export function markSignedIn(method) {
  try { localStorage.setItem("home_last_signin", method); } catch { /* no storage — the card just stays */ }
  $("demo-offer").classList.add("hidden");
}

// everSignedIn gates the demo card: an absent marker (or no storage at all,
// where nothing could ever have been recorded) reads as a newcomer.
export function everSignedIn() {
  try { return !!localStorage.getItem("home_last_signin"); } catch { return false; }
}

// ---- the card algorithm (#1112) ------------------------------------------------

// (DOORS lives in homestate.js.)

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
export function composeCard() {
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

export async function signIn() {
  setSignedOutBusy(true);
  verbs.setStatus("Confirming it’s you…", "busy");
  const { token, credId, prf, proof } = await runLogin(loginBegin);
  state.token = token;
  state.credId = credId;
  noteProof(proof); // fills the confirm-step pocket (Sign-in options)
  markSignedIn("passkey");
  verbs.persistSession(token, "passkey");
  const got = await fetchBlob(token);
  if (!got) {
    // Zero spaces is a SUCCESS state, not a dead end: land in the normal
    // signed-in view, empty, with the create affordance. A PRF result lets
    // this passkey seal future saves beside this browser's own wrap (same
    // shape as createPasskey — and like there, nothing is written until
    // the first space enrols).
    await verbs.startFreshVault(prf ? async (dek) => ({ [credId]: await wrapDEK(dek, await kekFromPRF(prf)) }) : null);
    verbs.setStatus("");
    verbs.showVault();
    return;
  }
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  let dek, opened;
  if (prf && wrapped) {
    try {
      dek = await unwrapDEK(wrapped, await kekFromPRF(prf));
      opened = await openBlob(got.bytes, dek);
    } catch {
      // 🤖 Its wrap was made where this passkey derives a different key: some
      // password managers differ between their app and their extension. That
      // wrap still works there, so it stays as it is.
    }
  }
  if (!opened) {
    // 🤖 A key that signs in but can't unlock here (no PRF, no wrap of its
    // own, or one it can't open): signed in is still signed in. This browser's
    // own wrap may open the list; otherwise the sealed card (approve, or a
    // phrase). A passkey with no wrap gets one then (homepasskeyentry.js).
    passkeyUsed({ credId, prf, entry: !wrapped });
    setSignedOutBusy(false);
    verbs.setStatus("");
    if (await verbs.openWithThisDevice(got)) { verbs.showVault(); return; }
    notePasskeyTried(credId, wrapped ? "wrongKey" : "noKey"); // the sealed card says so
    setVault(null);
    showSealedVault();
    return;
  }
  await verbs.adoptDEK(dek);
  setVault({ obj: opened.obj, keys: opened.keys, version: got.version });
  verbs.setStatus(""); // "Signed in" is obvious — the list appearing says it
  verbs.showVault();
  passkeyUsed({ credId, prf, entry: false }); // 🤖 it may open a list set aside by a fresh start
  // 🤖 A passkey sign-in on a new browser teaches it to open the vault on
  // its own from now on — the passkey is never needed here again.
  verbs.ensureDeviceWrap({ explicit: true }).then(showVaultIfVisible).catch(() => {});
}

// ---- create a sign-in (the up-front "Create your sign-in" action) --------------

// createPasskey registers a brand-new passkey and starts an empty vault under
// it, then lands in the (empty) spaces list like any sign-in. Reached from the
// up-front create button — quieter than Sign in, but never hidden behind a
// failed ceremony (see the header note).
export async function createPasskey() {
  setSignedOutBusy(true);
  verbs.setStatus("Creating your sign-in…", "busy");
  let reg;
  try {
    reg = await runRegister(registerBegin);
  } catch (e) {
    setRegisterBegin(null);
    verbs.prefetchRegister(); // options were spent — refresh for a retry
    if (e.message === "no-prf") {
      verbs.setStatus("This passkey can't unlock your saved spaces in this browser. Try your device's own passkeys, or sign in another way.", "error");
      setSignedOutBusy(false);
      return;
    }
    throw e;
  }
  state.token = reg.token;
  state.credId = reg.credId;
  noteProof(reg.proof); // register/finish mints one too (finishCeremony)
  markSignedIn("passkey"); // register/finish is a sign-in too (#1112)
  verbs.persistSession(reg.token, "passkey");

  const kek = await kekFromPRF(reg.prf);
  // Deliberately NOT persisted: no blob is written until the first space is
  // enrolled (enroll.js starts one under this passkey + this browser).
  // Blob-existence is the server's creation-eligibility gate — "has at least
  // one space" — and an empty vault saved here would quietly turn every
  // fresh passkey into an eligible account (the + stays hidden, but the API
  // wouldn't 403).
  await verbs.startFreshVault(async (dek) => ({ [reg.credId]: await wrapDEK(dek, kek) }));
  setSignedOutBusy(false);
  verbs.setStatus("Your sign-in is ready — next time it's one tap.", "ok");
  verbs.showVault();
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
export function engageSiwaCover() {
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
export function releaseApplePending() {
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

export function startAppleSignIn(e, opts = {}) {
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
export async function finishSiwa(idToken, backToMethods = false, intentStr = "") {
  verbs.setStatus("Confirming it’s you…", "busy");
  try {
    const res = await apiJSON("/api/siwa/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ identity_token: idToken }),
    });
    noteProof(res.proof); // fills the confirm-step pocket (Sign-in options)
    markSignedIn("apple");
    verbs.persistSession(res.token, "apple");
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
    verbs.setStatus("That Apple sign-in couldn’t be confirmed — try again.", "error");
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
export async function finishSiwaLink(idToken, markRaw) {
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
      setCombine({ kind: "apple" });
      showCombineOffer("methods-status");
    }
  } else {
    // No session survived the round trip (storage cleared mid-flight) — the
    // doors, with the outcome where the visitor will read it.
    verbs.setStatus(outcome.msg, outcome.kind === "ok" ? "" : "error");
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
// (GOOGLE_CLIENT_ID, MICROSOFT_CLIENT_ID and OIDC_WEB live in homestate.js.)

export function startOidcSignIn(provider, e, opts = {}) {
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

export async function finishOidc(rec, cred, backToMethods = false, intentStr = "") {
  const p = OIDC_WEB[rec.provider];
  verbs.setStatus("Confirming it’s you…", "busy");
  try {
    const res = await apiJSON(p.verify, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(oidcPayload(p, cred, rec)),
    });
    noteProof(res.proof);
    markSignedIn(rec.provider);
    verbs.persistSession(res.token, rec.provider);
    await enterAnchorSession(res);
  } catch {
    if (backToMethods && state.token) {
      await openMethods();
      methodsStatus("That " + p.display + " sign-in couldn’t be confirmed — try again.", "error");
      finishHomeLoader({ immediate: true });
      return;
    }
    verbs.setStatus("That " + p.display + " sign-in couldn’t be confirmed — try again.", "error");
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
export async function finishOidcLink(rec, cred, markRaw) {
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
      setCombine({ kind: rec.provider });
      showCombineOffer("methods-status");
    }
  } else {
    verbs.setStatus(outcome.msg, outcome.kind === "ok" ? "" : "error");
  }
  finishHomeLoader({ immediate: true });
}

// finishSiwaMergeProve is the merge-apple intent's return leg: the combine
// step sent the person to Apple to prove the OTHER account is theirs. The
// id_token verifies in SIGN-IN mode, but the answer is deliberately NOT
// adopted — the absorbed account's token+proof are held in memory for the
// merge only, and this tab's own (survivor) session resumes as-is.
export async function finishSiwaMergeProve(idToken) {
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
    verbs.setStatus("The combine couldn't resume — sign in and try again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  await openMethods();
  if (!creds) {
    methodsStatus("That Apple sign-in couldn’t be confirmed — try combining again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  setCombine({ kind: "apple", absorbedToken: creds.token, absorbedProof: creds.proof, absorbedExpires: creds.expires });
  openCombineStep(); // proven — lands straight on the spaces stage
  finishHomeLoader({ immediate: true });
}

// finishOidcMergeProve — finishSiwaMergeProve's provider twin: the combine
// step sent the person to Google/Microsoft/GitHub to prove the OTHER
// account; the answer is held for the merge, never adopted.
export async function finishOidcMergeProve(rec, cred) {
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
    verbs.setStatus("The combine couldn't resume — sign in and try again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  await openMethods();
  if (!creds) {
    methodsStatus("That " + p.display + " sign-in couldn't be confirmed — try combining again.", "error");
    finishHomeLoader({ immediate: true });
    return;
  }
  setCombine({ kind: rec.provider, absorbedToken: creds.token, absorbedProof: creds.proof, absorbedExpires: creds.expires });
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
        setDekKey(await importDEK(state.dek));
        const opened = await openBlob(got.bytes, dekKey);
        setVault({ obj: opened.obj, keys: opened.keys, version: got.version });
        verbs.showVault();
        verbs.ensureDeviceWrap().then(showVaultIfVisible).catch(() => {});
        return true;
      }
    }
    const saved = state.token ? { token: state.token } : verbs.persistedSession();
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
export function openEmailDoor() {
  emailDoorFrom = $("otherways").classList.contains("hidden") ? "signed-out" : "otherways";
  $("signed-out").classList.add("hidden");
  $("otherways").classList.add("hidden");
  $("reassure").classList.add("hidden");
  $("email-door").classList.remove("hidden");
  verbs.setStatus("");
  $("email-addr").focus();
}

// resetEmailDoor folds the door back to its address step (shared with
// signOut, so the next visitor never sees a half-finished code round trip).
export function resetEmailDoor() {
  $("email-door").classList.add("hidden");
  $("email-code-form").classList.add("hidden");
  $("email-form").classList.remove("hidden");
  $("email-note").classList.remove("hidden");
  $("email-addr").value = "";
  $("email-code").value = "";
}

export function closeEmailDoor() {
  resetEmailDoor();
  verbs.setStatus("");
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
export function openOtherWays() {
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  // The #newhere explainer follows the visible sign-in surface (revealNewhere).
  if (!$("newhere").classList.contains("hidden")) $("otherways").append($("newhere"));
  $("otherways").classList.remove("hidden");
  verbs.setStatus("");
  $("otherways-apple").focus();
}

export function closeOtherWays() {
  resetOtherWays();
  verbs.setStatus("");
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
  $("other-ways").focus();
}

// resetOtherWays parks the all-ways step and re-homes the #newhere explainer
// to its markup home — shared with the arrival paths (showVault and friends),
// so signing in from the step never strands either piece.
export function resetOtherWays() {
  $("otherways").classList.add("hidden");
  $("signed-out").append($("newhere"));
}

// revealNewhere shows the after-failure explainer on whichever sign-in
// surface is up — the passkey door sits on the main card only when promoted,
// so most ceremonies (and their failures) happen inside the all-ways step.
export function revealNewhere() {
  ($("otherways").classList.contains("hidden") ? $("signed-out") : $("otherways"))
    .append($("newhere"));
  $("newhere").classList.remove("hidden");
}

export async function sendEmailCode(e) {
  e.preventDefault();
  const email = $("email-addr").value.trim();
  setSignedOutBusy(true);
  verbs.setStatus("Sending your code…", "busy");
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
    if (verbs.joinReturnURL()) {
      try { localStorage.setItem(JOIN_EMAIL_KEY, stashJoinEmail(email, Date.now())); } catch { /* the code still works in this tab */ }
    }
    // The server answers the same 200 known-or-not (no enumeration), so this
    // line is honest for everyone.
    // The code step takes the address step's PLACE — not a row below it.
    verbs.setStatus("Check your email for a 6-digit code.", "");
    $("email-form").classList.add("hidden");
    $("email-note").classList.add("hidden");
    $("email-code-form").classList.remove("hidden");
    setSignedOutBusy(false);
    sendBtn.classList.remove("loading");
    $("email-code").focus();
  } catch (err) {
    verbs.setStatus(err.message || "Couldn’t send the code — try again.", "error");
    setSignedOutBusy(false);
    sendBtn.classList.remove("loading");
  }
}

export async function verifyEmailCode(e) {
  e.preventDefault();
  const email = $("email-addr").value.trim();
  const code = $("email-code").value.trim();
  setSignedOutBusy(true);
  verbs.setStatus("Checking your code…", "busy");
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
    verbs.persistSession(res.token, "email");
    await enterAnchorSession(res);
    setSignedOutBusy(false);
    verifyBtn.classList.remove("loading");
  } catch (err) {
    // The server's refusals are member-facing ("that code didn't work").
    verbs.setStatus(err.message || "That code didn’t work — try again.", "error");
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
export async function finishEmailLink(email, code) {
  verbs.setStatus("Confirming it’s you…", "busy");
  try {
    const res = await apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email, code }),
    });
    noteProof(res.proof); // fills the confirm-step pocket (Sign-in options)
    markSignedIn("email");
    verbs.persistSession(res.token, "email");
    await enterAnchorSession(res); // renders the landing beneath the cover
  } catch {
    // An expired or already-redeemed code: no brand moment — lift straight to
    // the doors and say what to do next.
    verbs.setStatus("That sign-in link has expired — request a fresh code.", "error");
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
export async function enterAnchorSession(res) {
  state.token = res.token;
  setDekKey(null);
  const got = res.created ? null : await fetchBlob(res.token);
  if (got) {
    if (await verbs.openWithThisDevice(got)) {
      verbs.setStatus("");
      verbs.showVault();
      return;
    }
    setVault(null);
    verbs.setStatus("");
    showSealedVault();
    return;
  }
  await verbs.startFreshVault(null);
  verbs.setStatus("");
  // 🤖 Mid-join, a fresh account gets its key made before heading back, so
  // the space's save completes silently (ensureVaultKeyForJoin).
  if (verbs.joinReturnURL()) { verbs.ensureVaultKeyForJoin("create"); return; }
  verbs.showVault();
}

// showVaultIfVisible re-renders the list after a quiet background change
// (a device wrap landing) without yanking anyone off another screen.
export function showVaultIfVisible() {
  if (vault && !$("vault").classList.contains("hidden")) verbs.showVault();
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
export function showSealedVault({ forApproval = false } = {}) {
  if (verbs.joinReturnURL() && !forApproval) { verbs.ensureVaultKeyForJoin("unlock"); return; }
  // 🤖 A join that lapsed before sign-in finished says so here too.
  if (joinSeenHere && !joinDeclined && !verbs.joinReturnURL()) {
    const t = verbs.takeJoinHere();
    if (t.lapsed) setLapsedJoin(t.lapsed);
  }
  if (lapsedJoin) verbs.setStatus(verbs.joinLapsedLine(), "error");
  verbs.hideJoinSteps();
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
  $("approve-view").classList.add("hidden");
  $("vault-sealed").classList.remove("hidden");
  $("sealed-phrase-slot").classList.add("hidden");
  $("sealed-phrase-cancel").classList.add("hidden");
  paintNewDevice(); // 🤖 what's known already, then the ways this account has
  paintSealedOptions();
}

// ---- sign-in errors (moved from home.js's wiring) ------------------------------

export function onSignInError(err) {
  // A friendly, specific line for what went wrong (ceremony-errors.js), with
  // the technical crumb parenthesised — it might just be the wrong passkey.
  // ANY failure or cancel reveals #newhere, the one place the create path
  // lives now: a cancelled prompt and a missing credential are deliberately
  // indistinguishable (NotAllowedError either way), so the explainer serves
  // both readings and only then offers "Create your passkey". It shows on
  // whichever surface ran the ceremony (main card or all-ways).
  verbs.setStatus(formatCeremonyError(err, "signin"), "error");
  revealNewhere();
  verbs.prefetchRegister(); // ready the create ceremony in case they're new
  setSignedOutBusy(false);
  verbs.prefetchLogin(); // options were spent — refresh for a retry
}

const onCreatePasskeyError = (err) => {
  verbs.setStatus(formatCeremonyError(err, "create"), "error");
  setSignedOutBusy(false);
};

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  $("signin").addEventListener("click", () => signIn().catch(onSignInError));
  $("create-passkey").addEventListener("click", () => createPasskey().catch(onCreatePasskeyError));
  $("apple-signin").addEventListener("click", startAppleSignIn);
  $("google-signin").addEventListener("click", (e) => startOidcSignIn("google", e));
  $("microsoft-signin").addEventListener("click", (e) => startOidcSignIn("microsoft", e));
  $("github-signin").addEventListener("click", (e) => startOidcSignIn("github", e));
  // The instant the Apple confirmation proceeds, this page navigates away —
  // the waiting face covers whatever frames remain (bfcache return releases it).
  window.addEventListener("pagehide", engageSiwaCover);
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
  $("otherways-email").addEventListener("click", openEmailDoor);
  $("otherways-passkey").addEventListener("click", () => signIn().catch(onSignInError));
}
