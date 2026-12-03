// 🤖 homeaddmethod.js: the add steps of Sign-in options, split out of home.js
// (docs/home-modules.md, slice 7): adding an email (send + verify a code),
// a passkey (one tap, so the ceremony keeps its user activation), Apple and
// the OIDC doors. A collision with another account hands off to the combine
// offer (homecombine.js).
//
// Eager: home.js's door returns land in these steps.
import { kekFromPRF, wrapDEK } from "/static/crypto.js";
import { apiJSON, runRegister } from "/static/backup-core.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import { t as pt } from "/static/phrasecopy.js";
import {
  dekKey, passkeyAddBegin, passkeyFlavour, setCombine, setPasskeyAddBegin, setPendingIntent, vault,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { devicesStatus } from "/static/homedevices.js";
import { canMakePhrase, leavePasskeyStep } from "/static/homephrase.js";
import {
  backToMethodsList, ceremonyProof, emailStepStatus, freshProof, labelNewEmail, noteProof,
  openMethodsConfirmStep, passkeyStepStatus, PROOF_TTL_MS, resetMethodsSteps, showMethodsScreen,
} from "/static/homemethods.js";
import { showCombineOffer } from "/static/homecombine.js";

const $ = (id) => document.getElementById(id);

// ---- the add steps --------------------------------------------------------------

// startAddApple begins the ADD-APPLE round trip: a fresh proof first —
// serially, via the confirm step when needed — then the ordinary Apple
// hand-off with the link marker, so the #siwa= return posts link:true
// instead of signing in (the proof rides sessionStorage beside the state;
// the server holds it to the same 5-minute window).
export function startAddApple(e) {
  const src = e && e.currentTarget;
  const go = (proof) => verbs.startAppleSignIn(
    // The pressed button spins when it's still on screen (the big first-add
    // button); a menu-born add has no visible button left, so a detached one
    // absorbs the spinner and the smoke cover carries the wait.
    { currentTarget: src && src.isConnected ? src : document.createElement("button") },
    { linkProof: { proof, expires: ceremonyProof ? ceremonyProof.expires : Date.now() + PROOF_TTL_MS } });
  const p = freshProof();
  if (p) { go(p); return; }
  setPendingIntent({ kind: "add-apple" });
  openMethodsConfirmStep();
}

// startAddOidc — the ADD round trip through any OIDC web door.
export function startAddOidc(provider, e) {
  const src = e && e.currentTarget;
  const go = (proof) => verbs.startOidcSignIn(provider,
    { currentTarget: src && src.isConnected ? src : document.createElement("button") },
    { select: true, linkProof: { proof, expires: ceremonyProof ? ceremonyProof.expires : Date.now() + PROOF_TTL_MS } });
  const p = freshProof();
  if (p) { go(p); return; }
  setPendingIntent({ kind: "add-" + provider });
  openMethodsConfirmStep();
}
export function startAddGoogle(e) { startAddOidc("google", e); }

// startAddEmail / startAddPasskey open their serial card steps — confirm
// first when the pocket is empty (list → confirm → the add step → list).
export function startAddEmail() {
  if (freshProof()) { openMethodsEmailStep(); return; }
  setPendingIntent({ kind: "add-email" });
  openMethodsConfirmStep();
}
export function startAddPasskey() {
  if (freshProof()) { openMethodsPasskeyStep(); return; }
  setPendingIntent({ kind: "add-passkey" });
  openMethodsConfirmStep();
}

export function openMethodsEmailStep() {
  resetMethodsSteps();
  showMethodsScreen("methods-email");
  $("methods-email-addr").focus();
}

export async function methodsEmailSend(e) {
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

export async function methodsEmailVerify(e) {
  e.preventDefault();
  const email = $("methods-email-addr").value.trim();
  const code = $("methods-email-code").value.trim();
  const proof = freshProof();
  if (!proof) {
    // The proof lapsed while the code round-tripped. The code survives —
    // link mode gates on the proof BEFORE redeeming (email.go) — so run the
    // confirm step again, then retry this exact verify.
    setPendingIntent({ kind: "verify-email", email, code });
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
export async function finishEmailAdd(email, code, proof) {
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
    setCombine({ kind: "email", email });
    showCombineOffer(onEmailStep ? "methods-email-status" : "methods-status");
  }
}

// The add-passkey step: one button, so navigator.credentials.create fires
// inside a fresh tap (Safari drops the activation across a network await).
// The register options are fetched WITH the proof at step open — that's what
// makes the new passkey attach to THIS account instead of minting a fresh
// one (webauthn.go's register/begin).
// (passkeyAddBegin lives in homestate.js.)

// 🤖 passkeyFlavour: "signin" (Sign-in options' "Add a passkey") or
// "unlock" (Ways to unlock's "Add another way to unlock" — E's words, and
// Back returns there).
// (passkeyFlavour lives in homestate.js.)
export function openMethodsPasskeyStep() {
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
    .then((v) => { setPasskeyAddBegin(v); })
    .catch(() => { setPasskeyAddBegin(null); });
}

export async function addPasskeyCeremony() {
  const btn = $("methods-passkey-create");
  btn.disabled = true;
  passkeyStepStatus("Creating your passkey…", "busy");
  let begin = passkeyAddBegin;
  setPasskeyAddBegin(null); // ceremony options are single-use
  try {
    if (!begin) {
      const proof = freshProof();
      if (!proof) {
        // Sat on this step past the window — the confirm step runs again,
        // then reopens here with fresh proof-carrying options.
        setPendingIntent({ kind: "add-passkey" });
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
        if (vault.version !== "0") await verbs.saveVault(); else verbs.stashPendingKeys();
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

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  $("methods-email-back").addEventListener("click", () => backToMethodsList("", "", { reload: false }));
  $("methods-email-form").addEventListener("submit", methodsEmailSend);
  $("methods-email-code-form").addEventListener("submit", methodsEmailVerify);
  $("methods-passkey-back").addEventListener("click", leavePasskeyStep);
  $("methods-passkey-create").addEventListener("click", addPasskeyCeremony);
}
