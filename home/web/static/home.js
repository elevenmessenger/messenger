// The home landing page: one "Sign in with Eleven" button that unlocks your
// list of spaces. A brand-new device (no passkey yet) can create one from the
// fallback link. All crypto is client-side (crypto.js); the WebAuthn ceremonies
// + blob I/O live in backup-core.js. Status renders inline — never a toast.
//
// "Sign in" is the friendly name for unlocking the encrypted key vault: the
// server only ever holds opaque ciphertext, never a usable key.

import {
  kekFromPRF, generateDEK, exportDEK, importDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import {
  apiJSON, beginLogin, beginRegister, runRegister, runLogin, fetchBlob, putBlob,
} from "/static/backup-core.js";

// ---- session state ----------------------------------------------------------
// Session-only on purpose (the design doc's web default): closing the tab
// forgets the DEK and link token, so signing in on a shared computer doesn't
// durably enrol it. A "trust this browser" persistence opt-in comes later.
const state = {
  get token() { return sessionStorage.getItem("home_token") || ""; },
  set token(v) { sessionStorage.setItem("home_token", v); },
  get dek() { return sessionStorage.getItem("home_dek") || ""; },
  set dek(v) { sessionStorage.setItem("home_dek", v); },
  get credId() { return sessionStorage.getItem("home_cred") || ""; },
  set credId(v) { sessionStorage.setItem("home_cred", v); },
};
let vault = null;     // { obj, keys, version } once unlocked
let dekKey = null;    // the imported CryptoKey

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

// Whether this home server offers self-serve space creation (set from
// /api/features). The create-a-space controls only appear when it's both
// enabled here and you're signed in.
let spacesEnabled = false;

// Ceremony options are pre-fetched so the button click reaches
// navigator.credentials.* synchronously — Safari drops the user activation
// across an intervening network await and rejects with NotAllowedError.
let loginBegin = null;
let registerBegin = null;
function prefetchLogin() {
  beginLogin().then((v) => { loginBegin = v; }).catch(() => { loginBegin = null; });
}
function prefetchRegister() {
  if (registerBegin) return;
  beginRegister().then((v) => { registerBegin = v; }).catch(() => { registerBegin = null; });
}

// ---- blob save ----------------------------------------------------------------

// saveVault seals the current vault and PUTs it, retrying once on a version
// race (re-fetch, re-apply our object over the merge base, re-seal). The list
// is tiny, so last-writer-wins per entry is fine at this stage.
async function saveVault() {
  for (let attempt = 0; attempt < 2; attempt++) {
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
    vault = { obj: { ...opened.obj, servers: [...merged.values()] }, keys: opened.keys, version: cur.version };
  }
  throw new Error("could not save after retry");
}

// ---- sign in ------------------------------------------------------------------

async function signIn() {
  $("signin").disabled = true;
  setStatus("Waiting for your passkey…", "busy");
  const { token, credId, prf } = await runLogin(loginBegin);
  state.token = token;
  state.credId = credId;
  const got = await fetchBlob(token);
  if (!got) {
    setStatus("Signed in, but no spaces are saved to this passkey yet.", "error");
    $("signin").disabled = false;
    return;
  }
  if (!prf) {
    setStatus("Signed in, but this browser didn't return a PRF result, so your spaces can't be unlocked here.", "error");
    $("signin").disabled = false;
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("This passkey isn't one of this account's keys.", "error");
    $("signin").disabled = false;
    return;
  }
  dekKey = await unwrapDEK(wrapped, kek);
  state.dek = await exportDEK(dekKey);
  const opened = await openBlob(got.bytes, dekKey);
  vault = { obj: opened.obj, keys: opened.keys, version: got.version };
  setStatus("Signed in.", "ok");
  showVault();
}

// ---- create (fallback for a brand-new device) --------------------------------

async function createPasskey() {
  $("create").disabled = true;
  setStatus("Waiting for your passkey…", "busy");
  let reg;
  try {
    reg = await runRegister(registerBegin);
  } catch (e) {
    registerBegin = null; prefetchRegister(); // spent — refresh for a retry
    if (e.message === "no-prf") {
      setStatus("This passkey manager can't protect your keys here (no PRF support). You can still use add-device links to move between devices.", "error");
      $("create").disabled = false;
      return;
    }
    throw e;
  }
  state.token = reg.token;
  state.credId = reg.credId;

  const kek = await kekFromPRF(reg.prf);
  dekKey = await generateDEK();
  state.dek = await exportDEK(dekKey);
  vault = {
    obj: { v: 1, servers: [] },
    keys: { [reg.credId]: await wrapDEK(dekKey, kek) },
    version: "0",
  };
  await saveVault();
  setStatus("Your Eleven passkey is ready. Spaces you save will appear here.", "ok");
  showVault();
}

// ---- spaces list --------------------------------------------------------------

function showVault() {
  $("newhere").classList.add("hidden");
  $("vault").classList.remove("hidden");
  if (spacesEnabled) $("space-section").classList.remove("hidden");
  const list = $("server-list");
  list.textContent = "";
  const servers = vault.obj.servers || [];
  if (!servers.length) {
    const li = document.createElement("li");
    li.className = "empty";
    li.textContent = "No spaces saved yet — save one from its chat page and it'll appear here.";
    list.append(li);
  }
  for (const s of servers) {
    const li = document.createElement("li");
    const name = document.createElement("a");
    name.className = "name";
    name.href = s.url;
    name.textContent = s.name || new URL(s.url).host;
    const url = document.createElement("span");
    url.className = "url";
    url.textContent = s.url;
    li.append(name, url);
    list.append(li);
  }
}

// ---- create a new space -------------------------------------------------------

// createSpace asks this home server to provision a brand-new Eleven space for
// the signed-in user (POST /api/spaces, link-token auth), then folds it into
// the vault so sign-in always finds the way back. The vault must be unlocked:
// that's how we hold the DEK to save the new entry (and the link token to ask).
async function createSpace() {
  if (!vault) {
    spaceStatus("Sign in first — your new space is saved into your account.", "error");
    return;
  }
  const btn = $("new-space");
  btn.disabled = true; // one space per click — a double-tap would spend quota twice
  spaceStatus("Building your space…", "busy");
  try {
    const res = await fetch("/api/spaces", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token },
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) {
      // Structured errors carry a member-facing message (quota, at-capacity).
      spaceStatus(body.message || body.error || `Couldn't create a space (HTTP ${res.status}).`, "error");
      return;
    }
    // Save it into the vault (last-writer-wins per url, like the add form).
    const url = body.url;
    const host = new URL(url).host;
    vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
    vault.obj.servers.push({ url, name: host });
    let saved = true;
    try {
      await saveVault();
    } catch {
      // The space exists even if the vault write raced; say so but still show it.
      saved = false;
    }
    showVault();
    showNewSpaceResult(host, body.setup_link || url, saved);
    spaceStatus("");
  } finally {
    btn.disabled = false;
  }
}

function showNewSpaceResult(host, openLink, saved) {
  const box = $("new-space-result");
  box.classList.remove("hidden");
  box.textContent = "";

  const ready = document.createElement("p");
  ready.className = "status ok";
  ready.textContent = "Your space " + host + " is ready.";

  const a = document.createElement("a");
  a.className = "btn-link";
  a.href = openLink;
  a.target = "_blank";
  a.rel = "noopener";
  a.textContent = "Open your new space →";

  const note = document.createElement("p");
  note.className = "sub";
  note.textContent = saved
    ? "This one-time link makes you the keyholder. It's saved to your account below."
    : "This one-time link makes you the keyholder. Couldn't save it just now — add it below to be safe.";

  box.append(ready, a, note);
}

// ---- add-space form -----------------------------------------------------------

async function addServer(e) {
  e.preventDefault();
  const url = $("add-url").value.trim();
  const name = $("add-name").value.trim();
  if (!url || !vault) return;
  try { new URL(url); } catch { vaultStatus("That doesn't look like a URL.", "error"); return; }
  vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
  vault.obj.servers.push(name ? { url, name } : { url });
  vaultStatus("Saving…", "busy");
  await saveVault();
  $("add-url").value = "";
  $("add-name").value = "";
  vaultStatus("Saved.", "ok");
  showVault();
}

// ---- wiring -------------------------------------------------------------------

const onSignInError = (err) => {
  // Safari surfaces both a cancelled prompt and a missing credential as
  // NotAllowedError, so we can't tell "you cancelled" from "nothing to sign in
  // with". Offer the create fallback on either and keep the message honest.
  if (err && err.name === "NotAllowedError") {
    setStatus("No passkey was used. If this device is new, create your Eleven passkey below.", "");
  } else {
    setStatus((err && err.message) || String(err), "error");
  }
  $("newhere").classList.remove("hidden");
  prefetchRegister();
  $("signin").disabled = false;
  prefetchLogin(); // options were spent — refresh for a retry
};

const onCreateError = (err) => {
  if (err && err.name === "NotAllowedError") setStatus("Passkey prompt was dismissed.", "");
  else setStatus((err && err.message) || String(err), "error");
  $("create").disabled = false;
};

if (!window.PublicKeyCredential) {
  setStatus("This browser doesn't support passkeys.", "error");
  $("signin").disabled = true;
} else {
  prefetchLogin();
  $("signin").addEventListener("click", () => signIn().catch(onSignInError));
  $("create").addEventListener("click", () => createPasskey().catch(onCreateError));
}
$("new-space").addEventListener("click", () => createSpace().catch((err) => {
  if (err && err.name === "NotAllowedError") spaceStatus("Passkey prompt was dismissed.", "");
  else spaceStatus((err && err.message) || String(err), "error");
}));
$("add-form").addEventListener("submit", (e) => addServer(e).catch((err) => vaultStatus(err.message || String(err), "error")));

// Learn whether this home server offers self-serve space creation. If we're
// already signed in (session rehydrate below), reveal the controls too.
apiJSON("/api/features")
  .then((f) => { spacesEnabled = !!f.spaces; if (spacesEnabled && vault) $("space-section").classList.remove("hidden"); })
  .catch(() => { /* older home server without the endpoint: leave it hidden */ });

// Rehydrate a same-tab session (e.g. a reload): the DEK and token are still in
// sessionStorage, so the vault can reopen without a ceremony.
if (state.token && state.dek) {
  (async () => {
    try {
      const got = await fetchBlob(state.token);
      if (!got) return;
      dekKey = await importDEK(state.dek);
      const opened = await openBlob(got.bytes, dekKey);
      vault = { obj: opened.obj, keys: opened.keys, version: got.version };
      setStatus("Signed in (this session).", "ok");
      showVault();
    } catch { /* token or DEK went stale; the button still works */ }
  })();
}
