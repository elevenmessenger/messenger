// The enrolment page. An instance (e.g. family.luan.chat) navigates here (same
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

import {
  b64urlToBytes, kekFromPRF, generateDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import { beginRegister, beginLogin, runRegister, runLogin, fetchBlob, putBlob } from "/static/backup-core.js";

const $ = (id) => document.getElementById(id);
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
      ? "Backup complete. You can close this tab and return to Eleven."
      : "You can close this tab and return to Eleven.", withNonce ? "ok" : "");
    return;
  }
  if (!returnOrigin) return;
  const frag = withNonce && payload.nonce ? "#lchat_backup=" + encodeURIComponent(payload.nonce) : "";
  location.replace(returnOrigin + "/" + frag);
}

// ---- merge one entry into the (possibly new) blob ----------------------------

// Upsert the entry into a servers list by url (last-writer-wins per url).
function upsert(servers, entry) {
  const list = (servers || []).filter((s) => s.url !== entry.url);
  list.push(entry);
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

// createAndAdd: a brand-new backup whose first (and only) server is this entry.
async function createAndAdd() {
  disable();
  setStatus("Waiting for your passkey…");
  let reg;
  try {
    reg = await runRegister(regBegin);
  } catch (e) {
    if (e.message === "no-prf") {
      setStatus("This passkey manager can't protect a backup (no PRF support). You can still use add-device links to move between devices.", "error");
      enable();
      return;
    }
    throw e;
  }
  const kek = await kekFromPRF(reg.prf);
  const dek = await generateDEK();
  const vault = {
    obj: { v: 1, servers: [payload.entry] },
    keys: { [reg.credId]: await wrapDEK(dek, kek) },
    version: "0",
  };
  const sealed = await sealBlob(vault.obj, dek, vault.keys);
  const v = await putBlob(reg.token, sealed, vault.version);
  if (v === null) throw new Error("a backup already exists for this passkey — try 'I already have a backup'");
  succeed();
}

// addToExisting: sign in to an existing backup and add this entry to it.
async function addToExisting() {
  disable();
  setStatus("Waiting for your passkey…");
  const { token, credId, prf } = await runLogin(loginBegin);
  if (!prf) {
    setStatus("Signed in, but this browser didn't return a PRF result, so the backup can't be unlocked here.", "error");
    enable();
    return;
  }
  const got = await fetchBlob(token);
  if (!got) {
    setStatus("That passkey has no backup yet. Use 'Create a backup passkey' instead.", "error");
    enable();
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("This passkey isn't one of the backup's keys.", "error");
    enable();
    return;
  }
  const dek = await unwrapDEK(wrapped, kek);

  // If a DIFFERENT entry already exists for this host, adding would overwrite
  // the credentials the user already trusts. Anyone can open this popup with an
  // arbitrary fragment, so a page that knows the host could try to clobber a
  // real saved entry with junk — the generic "add" copy wouldn't reveal that.
  // Require an explicit, host-specific replace confirmation. An identical
  // re-save (same credentials) is a harmless no-op and skips the prompt.
  let cur = got, opened = await openBlob(got.bytes, dek);
  const existing = (opened.obj.servers || []).find((s) => s.url === payload.entry.url);
  if (existing && credFingerprint(existing) !== credFingerprint(payload.entry)) {
    const ok = await confirmReplace(existing);
    if (!ok) {
      // The original create/existing buttons were replaced by the prompt, so
      // this is terminal: leave a clear message; the user closes the window.
      $("actions").classList.add("hidden");
      setStatus("Kept your existing backup for this chat — nothing changed.", "ok");
      return;
    }
  }

  // Add the entry and save, retrying once on a version race.
  for (let attempt = 0; attempt < 2; attempt++) {
    const obj = { ...opened.obj, servers: upsert(opened.obj.servers, payload.entry) };
    const sealed = await sealBlob(obj, dek, opened.keys);
    const v = await putBlob(token, sealed, cur.version);
    if (v !== null) return succeed();
    cur = await fetchBlob(token);
    if (!cur) throw new Error("backup disappeared");
    opened = await openBlob(cur.bytes, dek);
  }
  throw new Error("couldn't save after a version conflict — try again");
}

// ---- UI plumbing --------------------------------------------------------------

function disable() { $("create").disabled = true; $("existing").disabled = true; }
function enable() { $("create").disabled = false; $("existing").disabled = false; }

// confirmReplace shows a distinct, host-specific prompt before overwriting an
// existing entry (never the generic "add" copy), and resolves the user's choice.
// All text is set via textContent — the names come from the attacker-influenced
// fragment, so they must never be interpolated as HTML.
function confirmReplace(existing) {
  return new Promise((resolve) => {
    const host = new URL(payload.entry.url).host;
    const actions = $("actions");
    actions.textContent = "";
    setStatus("");

    const q = document.createElement("p");
    q.textContent = `You already have "${existing.name || host}" saved for ${host}. ` +
      `Replace it with "${payload.entry.name || host}"? Your current saved access for this chat will be overwritten.`;

    const replace = document.createElement("button");
    replace.className = "primary";
    replace.textContent = "Replace saved backup";

    const cancel = document.createElement("button");
    cancel.textContent = "Keep what I have";

    // Disable both so a double-click can't resolve twice; the original
    // create/existing buttons were replaced by these, so we never touch them.
    const settle = (v) => { replace.disabled = true; cancel.disabled = true; resolve(v); };
    replace.addEventListener("click", () => settle(true));
    cancel.addEventListener("click", () => settle(false));

    actions.append(q, replace, cancel);
  });
}

function succeed() {
  $("actions").classList.add("hidden");
  setStatus("Added to your backup. Taking you back to your chat…", "ok");
  goBack(true); // returns with the one-time nonce so the instance trusts it
}

const onError = (err) => {
  try { console.error("[enrol] error", err && err.phase, err); } catch {}
  const phase = err && err.phase ? ` [${err.phase}]` : "";
  if (err && err.name === "NotAllowedError") {
    // NotAllowedError is WebAuthn's catch-all — a real user cancel, or the
    // browser aborting the ceremony. Surface the phase so we can tell which; a
    // bland "dismissed" hid the real signal.
    setStatus(`Passkey step blocked or cancelled${phase} (NotAllowedError). If you didn't cancel, try again.`, "error");
    enable();
    prefetch(); // refresh options so the retry has a live challenge
    return;
  }
  setStatus(`${(err && err.name) || "Error"}${phase}: ${(err && err.message) || String(err)}`, "error");
  enable();
  prefetch(); // a used/failed ceremony's options are spent — refresh for a retry
};

// ---- boot ---------------------------------------------------------------------

if (!payload) {
  setStatus("This page was opened without a valid request. Go back to your chat and use the “Back up” button.", "error");
  $("actions").classList.add("hidden");
} else if (!window.PublicKeyCredential) {
  setStatus("This browser doesn't support passkeys.", "error");
  $("actions").classList.add("hidden");
} else {
  const host = new URL(payload.entry.url).host;
  $("entry-name").textContent = payload.entry.name || host;
  $("entry-host").textContent = host;
  // Pre-fetch ceremony options now, while the user reads the card — so the click
  // reaches the authenticator inside the gesture (Safari activation, see prefetch).
  prefetch();
  $("create").addEventListener("click", () => createAndAdd().catch(onError));
  $("existing").addEventListener("click", () => addToExisting().catch(onError));

  // A way back without enrolling (same-tab navigation replaced the chat).
  const back = document.createElement("button");
  back.textContent = "Cancel";
  back.addEventListener("click", () => goBack(false));
  $("actions").append(back);
}
