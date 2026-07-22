// The enrolment page. An instance (e.g. family.example.com) navigates here (same
// tab) to add itself to the user's encrypted Eleven backup. Passkeys are bound
// to THIS origin, so the instance can't run the ceremony — it hands us the
// server entry (its URL + the user's session) in our URL FRAGMENT, which never
// reaches any server (same model as invite secrets). We show exactly what's
// being added, sign the user in, merge the entry into the encrypted blob, and
// redirect back to the instance with a one-time nonce it can verify.
//
// Sign-in offers the SAME DOORS as the home page (doors.js): a returning
// Apple/Google/Microsoft/GitHub/email person signs into the account they
// already have — the old passkey-only card steered exactly those people into
// minting a second account. The doors only find the account, though; the
// blob's key still lives behind a passkey's PRF (identity anchors can never
// decrypt — the one rule), so after an anchor sign-in the save step is either
// "unlock with your passkey" (existing spaces) or "create a key on this
// account" (the verify's ceremony proof binds the new passkey to THAT
// account, never a fresh one).
//
// Navigating doors round-trip through the provider: the card's context is
// stashed in home-origin sessionStorage (home_enrol_pending/_state), the
// state is "web-enroll."-prefixed so home's trampolines land the return
// fragment back on /enroll (webReturnPage, oidc.go), and boot resumes here.
//
// No inbound postMessage listener and no secret ever leaves here — the handoff
// in is one-way via the fragment, the handoff back is a redirect carrying only
// the nonce. The single trust control on the entry is the confirmation card
// below — the user sees what's being added before anything is written.

import {
  b64urlToBytes, kekFromPRF, generateDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import { beginRegister, beginLogin, runRegister, runLogin, fetchBlob, putBlob } from "/static/backup-core.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import { clearTombstone } from "/static/serverlist.js";
import { githubClientId, primaryDoor, appleAuthorizeURL, OIDC_WEB } from "/static/doors.js";

const $ = (id) => document.getElementById(id);
function setStatus(msg, kind) {
  const el = $("status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// Which doors are live here — same registry shape as the home page's; the
// GitHub door lights per-instance via the page's meta tag.
const DOORS = {
  apple: true, email: true, passkey: true,
  google: true, microsoft: true, github: !!githubClientId(),
};

// The navigating doors' round-trip stash (this origin's sessionStorage,
// one-shot): the card's whole context, and the state/nonce that must
// round-trip. Namespaced apart from the home page's markers so an abandoned
// trip from either page can never misroute the other.
const PENDING_KEY = "home_enrol_pending";
const STATE_KEY = "home_enrol_state";
function consume(key) {
  try {
    const v = sessionStorage.getItem(key);
    sessionStorage.removeItem(key);
    return v ? JSON.parse(v) : null;
  } catch { return null; }
}

// ---- read the entry from our fragment ----------------------------------------

function parsePayload(p) {
  if (!p || !p.entry || typeof p.entry.url !== "string") return null;
  // The entry URL must parse — it's where we send the user back to.
  try { new URL(p.entry.url); } catch { return null; }
  return p;
}

function readPayload() {
  const raw = location.hash.slice(1);
  if (!raw) return null;
  try {
    return parsePayload(JSON.parse(new TextDecoder().decode(b64urlToBytes(raw))));
  } catch {
    return null;
  }
}

// A door's return leg: the trampoline lands #siwa=/#oidc=/#oauth= here (the
// "web-enroll." state routing), the same fragments the home page's boot
// routers consume on /.
function readReturnFragment() {
  const h = location.hash;
  let m;
  if ((m = h.match(/^#siwa=([^&]+)&state=([^&]+)$/))) return { kind: "siwa", cred: decodeURIComponent(m[1]), state: decodeURIComponent(m[2]) };
  if ((m = h.match(/^#oidc=([^&]+)&state=([^&]+)$/))) return { kind: "oidc", cred: decodeURIComponent(m[1]), state: decodeURIComponent(m[2]) };
  if ((m = h.match(/^#oauth=([^&]+)&state=([^&]+)$/))) return { kind: "oauth", cred: decodeURIComponent(m[1]), state: decodeURIComponent(m[2]) };
  return null;
}

const doorReturn = readReturnFragment();
let payload = null;
let entryIcon = null;
let pendingState = null;

if (doorReturn) {
  // Resume the trip: the fragment payload was scrubbed before we left, so
  // the card's context comes from the stash — and the state must round-trip
  // exactly, or this return belongs to no trip we started.
  const pend = consume(PENDING_KEY);
  pendingState = consume(STATE_KEY);
  if (pend && pendingState && pendingState.state === doorReturn.state) {
    payload = parsePayload(pend.payload);
    if (typeof pend.icon === "string") entryIcon = pend.icon;
  }
} else {
  payload = readPayload();
}
// Drop the secret-bearing fragment from the address bar as soon as we've read it.
try { history.replaceState(null, "", location.pathname); } catch {}

// The instance may pass a small branding photo for the confirmation card. It's
// display-only chrome and untrusted (anyone can craft a fragment), so we accept
// it only if it's an inline image data: URI, render it via .src (never innerHTML),
// and keep it OUT of the persisted entry — the backup blob is size-capped, and the
// photo is public branding, not part of the credentials. (A door round trip
// re-validates the stashed copy through this same gate.)
if (payload && payload.entry && typeof payload.entry.icon === "string") {
  entryIcon = payload.entry.icon;
  delete payload.entry.icon;
}
if (entryIcon && !/^data:image\/(png|jpeg|webp);base64,/.test(entryIcon)) entryIcon = null;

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

// The last-used marker the door cards re-order by — shared with the home page
// and the native apps (the #1112 rule reads across surfaces).
function markSignedIn(method) {
  try { localStorage.setItem("home_last_signin", method); } catch {}
}

// saveSecurely is the passkey door: sign in to the account you already have and
// add this chat to it.
async function saveSecurely() {
  disable();
  setStatus("Looking for your sign-in…", "busy");
  let login;
  try {
    login = await runLogin(loginBegin);
  } catch (e) {
    // NotAllowedError here means no sign-in on an authenticator (or the
    // prompt was dismissed). The other doors are the recovery — a returning
    // Apple/Google/email person's account is behind one of them, and only
    // someone who KNOWS they're new should create (the up-front button).
    // Funneling this failure into "create" was exactly how second accounts
    // got minted.
    if (e && e.name === "NotAllowedError") {
      enable();
      revealAllDoors();
      setStatus("No sign-in was found here — or the prompt was cancelled. Try another way below, or create a new sign-in.");
      return;
    }
    throw e;
  }
  markSignedIn("passkey");
  await addWithLogin(login);
}

// createBlobFor writes a fresh backup whose only server is this entry, keyed to
// the given credential. Shared by "create a new passkey", the "signed in but
// no backup yet" case, and the anchor door's create-key step, so all of them
// start a backup rather than fragmenting.
async function createBlobFor({ token, credId, prf }) {
  const kek = await kekFromPRF(prf);
  const dek = await generateDEK();
  const vault = {
    obj: { v: 1, servers: [payload.entry] },
    keys: { [credId]: await wrapDEK(dek, kek) },
    version: "0",
  };
  const sealed = await sealBlob(vault.obj, dek, vault.keys);
  const v = await putBlob(token, sealed, vault.version);
  if (v === null) throw new Error("That's already set up — sign in instead.");
  succeed();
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
      setStatus("This device can't protect your sign-in here (no PRF support). You can still use add-device links to move between devices.", "error");
      enable();
      return;
    }
    throw e;
  }
  markSignedIn("passkey");
  await createBlobFor(reg);
}

// addWithLogin adds this chat to the backup behind an already-signed-in passkey.
async function addWithLogin({ token, credId, prf }) {
  if (!prf) {
    setStatus("Signed in, but this browser couldn't unlock your saved spaces here (no PRF result).", "error");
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

  // If an entry with DIFFERENT credentials already exists for this host, adding
  // would overwrite the credentials the user already trusts. Anyone can open
  // this page with an arbitrary fragment, so a page that knows the host could
  // try to clobber a real saved entry with junk — a silent add wouldn't reveal
  // that. Require an explicit, host-specific replace confirmation.
  // Two cases merge silently instead: an identical re-save (harmless no-op),
  // and an existing entry with NO credentials — the address-only stub the
  // create-a-space flow saves. There's nothing to clobber; enrolment upgrades
  // the stub with this space's key (and its real name).
  let cur = got, opened = await openBlob(got.bytes, dek);
  const existing = (opened.obj.servers || []).find((s) => s.url === payload.entry.url);
  if (existing && existing.credentials && credFingerprint(existing) !== credFingerprint(payload.entry)) {
    const ok = await confirmReplace(existing);
    if (!ok) {
      // The replace prompt took over the card, so this is terminal: leave a
      // clear message; the user goes back / closes the window.
      $("actions").classList.add("hidden");
      $("step-actions").classList.add("hidden");
      setStatus("Kept your existing access to this chat — nothing changed.", "ok");
      return;
    }
  }

  // Add the entry and save, retrying once on a version race. An explicit save
  // beats a removal tombstone (serverlist.js): re-enrolling a space the user
  // deleted on the home page must actually bring it back.
  for (let attempt = 0; attempt < 2; attempt++) {
    const obj = { ...opened.obj, servers: upsert(opened.obj.servers, payload.entry) };
    obj.removed = clearTombstone(obj.removed, payload.entry.url);
    if (!obj.removed) delete obj.removed;
    const sealed = await sealBlob(obj, dek, opened.keys);
    const v = await putBlob(token, sealed, cur.version);
    if (v !== null) return succeed();
    cur = await fetchBlob(token);
    if (!cur) throw new Error("backup disappeared");
    opened = await openBlob(cur.bytes, dek);
  }
  throw new Error("couldn't save after a version conflict — try again");
}

// ---- the anchor doors (Apple / Google / Microsoft / GitHub / email) ----------

// Same-origin JSON POST for the door verifies (enroll's CSP pins connect-src
// to self; every endpoint here is home's own). Short server copy surfaces
// verbatim — it's written for members.
async function apiJSON(path, body) {
  const r = await fetch(path, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  if (!r.ok) {
    const text = (await r.text()).trim();
    throw new Error(text && text.length <= 120 ? text : "Eleven turned that down (" + r.status + "). Try again in a moment.");
  }
  return r.json();
}

// A navigating door replaces this document, so the card's whole context is
// stashed first; the "web-enroll." state routes the provider's return back
// to this page (home's trampolines).
function departVia(kind, provider, e) {
  const btn = e.currentTarget;
  const hex = () => Array.from(crypto.getRandomValues(new Uint8Array(16)),
    (b) => b.toString(16).padStart(2, "0")).join("");
  const st = "web-enroll." + hex();
  const nonce = hex();
  try {
    sessionStorage.setItem(PENDING_KEY, JSON.stringify({ payload, icon: entryIcon }));
    sessionStorage.setItem(STATE_KEY, JSON.stringify({ kind, provider, state: st, nonce }));
  } catch {
    setStatus("This browser is blocking storage, so that way in can't finish here — try the passkey door instead.", "error");
    return;
  }
  disable();
  btn.classList.add("loading");
  location.href = kind === "siwa" ? appleAuthorizeURL(st) : OIDC_WEB[provider].authorize(st, nonce, false);
}

// The return leg: verify the provider's credential, then continue to the save.
async function finishDoorReturn() {
  $("actions").classList.add("hidden");
  setStatus("Signing you in…", "busy");
  try {
    let fin;
    if (doorReturn.kind === "siwa") {
      fin = await apiJSON("/api/siwa/verify", { identity_token: doorReturn.cred, nonce: "" });
      markSignedIn("apple");
    } else if (doorReturn.kind === "oauth") {
      fin = await apiJSON("/api/oidc/github/verify", { code: doorReturn.cred });
      markSignedIn("github");
    } else {
      const p = OIDC_WEB[pendingState.provider];
      fin = await apiJSON(p.verify, { identity_token: doorReturn.cred, nonce: pendingState.nonce || "" });
      markSignedIn(pendingState.provider);
    }
    await finishAnchor(fin);
  } catch (e) {
    backToDoors((e && e.message) || "That sign-in didn't complete — try again.");
  }
}

// After any anchor door: the account is found, but an identity anchor can
// never decrypt (the one rule) — the save needs a passkey's PRF. Existing
// backup → unlock with the passkey that holds it; none → mint a passkey ON
// this account (the verify's fresh ceremony proof binds register/begin to it,
// which is exactly what keeps a second account from ever being created).
async function finishAnchor(fin) {
  setStatus("Checking your account…", "busy");
  let got;
  try {
    got = await fetchBlob(fin.token);
  } catch {
    backToDoors("Signed in, but Eleven couldn't be reached to check your spaces — try again in a moment.");
    return;
  }
  if (got) return showUnlockStep();
  showCreateKeyStep(fin);
}

// The account already holds spaces: the passkey that sealed them is the only
// unlock. A failed assertion here is honest about why — never a create-fork.
function showUnlockStep() {
  const actions = stepPane();
  setStatus("You're signed in. Your saved spaces open with your passkey — unlock to add this chat.");

  const unlock = document.createElement("button");
  unlock.textContent = "Unlock with your passkey";
  unlock.addEventListener("click", async () => {
    disable();
    setStatus("Unlocking…", "busy");
    let login;
    try {
      login = await runLogin(loginBegin);
    } catch (e) {
      prefetch();
      enable();
      if (e && e.name === "NotAllowedError") {
        setStatus("That didn't unlock your spaces. If your passkey lives on another device, finish there — this chat can wait.", "error");
        return;
      }
      setStatus(formatCeremonyError(e, "signin"), "error");
      return;
    }
    await addWithLogin(login).catch((e) => onError(e, "signin"));
  });

  const back = document.createElement("button");
  back.className = "secondary";
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));

  actions.append(unlock, back);
}

// A fresh (or space-less) account: give IT a key here. register/begin rides
// the verify's ceremony proof, so the new passkey lands on the signed-in
// account — the account-fork this page used to cause is structurally gone.
function showCreateKeyStep(fin) {
  const actions = stepPane();
  setStatus("You're signed in. One step left: a key on this device seals this chat to your account.");

  // Pre-fetch the proof-bound options now, while the user reads — the click
  // must reach the authenticator without an intervening network await
  // (Safari activation, same as prefetch()).
  let boundBegin = fetch("/api/register/begin", {
    method: "POST",
    headers: { "X-Ceremony-Proof": fin.proof || "" },
  }).then((r) => (r.ok ? r.json() : Promise.reject(new Error(String(r.status)))))
    .catch(() => null);

  const create = document.createElement("button");
  create.textContent = "Create your key & save";
  create.addEventListener("click", async () => {
    disable();
    setStatus("Creating your key…", "busy");
    const begin = await boundBegin;
    boundBegin = null;
    if (!begin) {
      // The proof lives five minutes — a long pause on this card outlives it.
      enable();
      backToDoors("That took a little while — sign in again and this will be quick.");
      return;
    }
    let reg;
    try {
      reg = await runRegister(begin);
    } catch (e) {
      enable();
      if (e.message === "no-prf") {
        setStatus("This device can't protect your sign-in here (no PRF support). You can still use add-device links to move between devices.", "error");
        return;
      }
      setStatus(formatCeremonyError(e, "create"), "error");
      return;
    }
    await createBlobFor(reg).catch((e) => onError(e, "create"));
  });

  const back = document.createElement("button");
  back.className = "secondary";
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));

  actions.append(create, back);
}

// ---- the email door ------------------------------------------------------------

const floor = (ms) => new Promise((r) => setTimeout(r, ms));

function openEmailDoor() {
  $("actions").classList.add("hidden");
  $("email-door").classList.remove("hidden");
  // Serial steps start at the address — a trip that folded back mid-flow
  // must not reopen on a stale code form.
  $("code-form").classList.add("hidden");
  $("email-form").classList.remove("hidden");
  setStatus("");
  $("email-addr").focus();
}

function closeEmailDoor() {
  $("email-door").classList.add("hidden");
  $("code-form").classList.add("hidden");
  $("email-form").classList.remove("hidden");
  $("actions").classList.remove("hidden");
  setStatus("");
}

function wireEmailDoor() {
  $("email-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const email = $("email-addr").value.trim();
    if (!email) return;
    $("email-send").disabled = true;
    setStatus("Sending your code…", "busy");
    try {
      // The floor mirrors the home page's (~900ms): an instant send reads as
      // a glitch — and the 200 is the same known-or-not either way.
      await Promise.all([apiJSON("/api/email/request", { email }), floor(900)]);
      $("email-form").classList.add("hidden");
      $("code-form").classList.remove("hidden");
      setStatus("Check your email — the code is good for 15 minutes.");
      $("email-code").focus();
    } catch (err) {
      setStatus((err && err.message) || "Couldn't send the code — try again.", "error");
    }
    $("email-send").disabled = false;
  });
  $("code-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const email = $("email-addr").value.trim();
    const code = $("email-code").value.trim();
    if (!code) return;
    $("email-verify").disabled = true;
    setStatus("Signing you in…", "busy");
    try {
      const [fin] = await Promise.all([apiJSON("/api/email/verify", { email, code }), floor(1200)]);
      markSignedIn("email");
      $("email-door").classList.add("hidden");
      await finishAnchor(fin);
    } catch (err) {
      setStatus((err && err.message) || "That code didn't work — try again.", "error");
    }
    $("email-verify").disabled = false;
  });
  $("email-back").addEventListener("click", closeEmailDoor);
}

// ---- UI plumbing --------------------------------------------------------------

// The post-sign-in steps render into #step-actions, NEVER by wiping the
// doors card — a stale step (a ceremony proof outliving its five minutes)
// folds back to the intact doors instead of a dead card.
function stepPane() {
  const el = $("step-actions");
  el.textContent = "";
  $("actions").classList.add("hidden");
  el.classList.remove("hidden");
  return el;
}
function backToDoors(msg) {
  $("step-actions").classList.add("hidden");
  $("actions").classList.remove("hidden");
  composeDoors();
  setStatus(msg || "", msg ? "error" : "");
}

// Disable/enable every button currently in play — the set changes as the
// flow morphs (doors → unlock/create-key, or the replace prompt), so target
// both panes.
function setBusy(busy) {
  document.querySelectorAll("#actions button, #step-actions button")
    .forEach((b) => { b.disabled = busy; });
}
function disable() { setBusy(true); }
function enable() { setBusy(false); }

// The doors card: ONE primary door — last-used when known, else the platform
// default — with the rest behind "Other ways to sign in" (the home card's
// rule), and the up-front "I'm new" path always visible beneath the divider.
const DOOR_IDS = {
  apple: "door-apple", google: "door-google", microsoft: "door-microsoft",
  github: "door-github", email: "door-email", passkey: "save",
};
let showAllDoors = false;
function composeDoors() {
  const primary = primaryDoor(DOORS);
  for (const [door, id] of Object.entries(DOOR_IDS)) {
    $(id).classList.toggle("hidden", !DOORS[door] || !(showAllDoors || door === primary));
  }
  $("otherways").classList.toggle("hidden", showAllDoors);
}
function revealAllDoors() {
  showAllDoors = true;
  composeDoors();
}

// confirmReplace shows a distinct, host-specific prompt before overwriting an
// existing entry (never the generic "add" copy), and resolves the user's choice.
// All text is set via textContent — the names come from the attacker-influenced
// fragment, so they must never be interpolated as HTML.
function confirmReplace(existing) {
  return new Promise((resolve) => {
    const host = new URL(payload.entry.url).host;
    const actions = stepPane();
    setStatus("");

    const q = document.createElement("p");
    q.textContent = `You already have "${existing.name || host}" saved for ${host}. ` +
      `Replace it with "${payload.entry.name || host}"? Your current saved access for this chat will be overwritten.`;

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

function succeed() {
  $("actions").classList.add("hidden");
  $("step-actions").classList.add("hidden");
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
  setStatus("Saved. Taking you back to your chat…", "ok");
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
  const host = new URL(payload.entry.url).host;
  $("entry-name").textContent = payload.entry.name || host;
  $("entry-host").textContent = host;
  if (entryIcon) {
    const img = $("entry-icon");
    img.src = entryIcon; // validated data:image URI; set via .src, never innerHTML
    img.classList.remove("hidden");
    $("entry-glyph").classList.add("hidden"); // the photo takes the glyph's spot
  }
}
if (payload && !window.PublicKeyCredential) {
  // Every save ultimately seals under a passkey's PRF, whichever door found
  // the account — a browser with no WebAuthn can't finish here at all.
  setStatus("This browser can't sign you in — try another browser.", "error");
  $("actions").classList.add("hidden");
} else if (payload) {
  // Pre-fetch ceremony options now, while the user reads the card — so a
  // passkey click reaches the authenticator inside the gesture (Safari
  // activation, see prefetch): regBegin covers "I'm new", loginBegin sign-in.
  prefetch();
  composeDoors();
  wireEmailDoor();

  $("save").addEventListener("click", () => saveSecurely().catch((e) => onError(e, "signin")));
  $("create-new").addEventListener("click", () => createAndAdd().catch((e) => onError(e, "create")));
  $("otherways").addEventListener("click", revealAllDoors);
  $("door-apple").addEventListener("click", (e) => departVia("siwa", "apple", e));
  $("door-google").addEventListener("click", (e) => departVia("oidc", "google", e));
  $("door-microsoft").addEventListener("click", (e) => departVia("oidc", "microsoft", e));
  $("door-github").addEventListener("click", (e) => departVia("oauth", "github", e));
  $("door-email").addEventListener("click", openEmailDoor);

  // A way back without saving (same-tab navigation replaced the chat).
  const back = document.createElement("button");
  back.className = "secondary";
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));
  $("actions").append(back);

  if (doorReturn) finishDoorReturn();
}
