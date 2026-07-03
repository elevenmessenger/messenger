// The enrolment popup. An instance page (e.g. family.luan.chat) opens this as a
// popup to add itself to the user's passkey-protected backup. Passkeys are
// bound to THIS origin, so the instance can't run the ceremony — it hands us the
// server entry (its URL + the user's session) in our URL FRAGMENT, which never
// reaches any server (same model as invite secrets). We show exactly what's
// being added, run the passkey ceremony here, merge it into the encrypted blob,
// and post only a boolean result back to the opener.
//
// Deliberately NO inbound postMessage listener: the handoff is one-way via the
// fragment, so there's no cross-origin receiver to spoof (see the removed stub
// in home.js history + the design doc). The single trust control is the
// confirmation card below — the user sees the entry before anything is written.

import {
  b64urlToBytes, kekFromPRF, generateDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import { runRegister, runLogin, fetchBlob, putBlob } from "/static/backup-core.js";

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
    // The entry URL must parse — we derive the postMessage target origin from it.
    new URL(p.entry.url);
    return p;
  } catch {
    return null;
  }
}

const payload = readPayload();
// Drop the secret-bearing fragment from the address bar as soon as we've read it.
try { history.replaceState(null, "", location.pathname); } catch {}

let targetOrigin = null;
if (payload) targetOrigin = new URL(payload.entry.url).origin;

// ---- result channel: popup -> opener (the ONLY postMessage) ------------------

let resultSent = false;
function postResult(ok) {
  if (resultSent) return;
  resultSent = true;
  // Target the entry's origin explicitly: postMessage only delivers if the
  // opener's origin matches, and we never broadcast to "*". We send just the
  // boolean — never blob contents, tokens, or keys.
  try { window.opener?.postMessage({ type: "eleven-enroll-result", ok: !!ok }, targetOrigin); } catch {}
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

// createAndAdd: a brand-new backup whose first (and only) server is this entry.
async function createAndAdd() {
  disable();
  setStatus("Waiting for your passkey…");
  let reg;
  try {
    reg = await runRegister();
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
  const { token, credId, prf } = await runLogin();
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
  postResult(true);
  $("actions").classList.add("hidden");
  setStatus("Added to your backup. You can close this window.", "ok");
}

const onError = (err) => {
  if (err.name === "NotAllowedError") { setStatus("Passkey prompt was dismissed."); enable(); return; }
  setStatus(err.message || String(err), "error");
  enable();
  postResult(false);
};

// ---- boot ---------------------------------------------------------------------

if (!payload) {
  setStatus("This window was opened without a valid request. Close it and try again from your chat.", "error");
  $("actions").classList.add("hidden");
} else if (!window.opener) {
  setStatus("This page is meant to open from your chat's “Back up” button.", "error");
  $("actions").classList.add("hidden");
} else if (!window.PublicKeyCredential) {
  setStatus("This browser doesn't support passkeys.", "error");
  $("actions").classList.add("hidden");
} else {
  const host = new URL(payload.entry.url).host;
  $("entry-name").textContent = payload.entry.name || host;
  $("entry-host").textContent = host;
  $("create").addEventListener("click", () => createAndAdd().catch(onError));
  $("existing").addEventListener("click", () => addToExisting().catch(onError));
}
