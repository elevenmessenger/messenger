// The home page: create a backup passkey, restore, manage devices. All crypto
// is client-side (see crypto.js); this file owns the WebAuthn ceremonies and
// the (deliberately minimal) DOM. Status and errors always render inline in
// each section — never a floating toast.

import {
  b64urlToBytes, bytesToB64url, prfEvalInput, kekFromPRF,
  generateDEK, exportDEK, importDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";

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

function setStatus(id, msg, kind) {
  const el = $(id);
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// ---- WebAuthn plumbing ---------------------------------------------------------

async function api(path, opts = {}) {
  const res = await fetch(path, opts);
  if (!res.ok) throw new Error((await res.text().catch(() => "")).trim() || `HTTP ${res.status}`);
  return res;
}

async function apiJSON(path, opts) {
  return (await api(path, opts)).json();
}

// The server speaks the WebAuthn JSON wire format (base64url strings); the
// browser API wants ArrayBuffers. Decode just the fields we use.
function decodePublicKeyOptions(publicKey) {
  const out = { ...publicKey, challenge: b64urlToBytes(publicKey.challenge) };
  if (publicKey.user) out.user = { ...publicKey.user, id: b64urlToBytes(publicKey.user.id) };
  for (const k of ["excludeCredentials", "allowCredentials"]) {
    if (publicKey[k]) out[k] = publicKey[k].map((c) => ({ ...c, id: b64urlToBytes(c.id) }));
  }
  return out;
}

// Serialize a credential for the server, by hand: it guarantees the PRF
// results (secret key material!) never ride along — only `enabled` survives.
function credentialToJSON(cred) {
  const r = cred.response;
  const ext = cred.getClientExtensionResults();
  const out = {
    id: cred.id,
    rawId: bytesToB64url(new Uint8Array(cred.rawId)),
    type: cred.type,
    clientExtensionResults: ext.prf ? { prf: { enabled: !!ext.prf.enabled } } : {},
    response: { clientDataJSON: bytesToB64url(new Uint8Array(r.clientDataJSON)) },
  };
  if (r.attestationObject) out.response.attestationObject = bytesToB64url(new Uint8Array(r.attestationObject));
  if (r.authenticatorData) out.response.authenticatorData = bytesToB64url(new Uint8Array(r.authenticatorData));
  if (r.signature) out.response.signature = bytesToB64url(new Uint8Array(r.signature));
  if (r.userHandle) out.response.userHandle = bytesToB64url(new Uint8Array(r.userHandle));
  return out;
}

function prfOutputOf(cred) {
  const first = cred.getClientExtensionResults().prf?.results?.first;
  return first ? new Uint8Array(first) : null;
}

// login runs a full assertion ceremony (with PRF eval) and stores the
// resulting link token. Returns { prf, proof, credId }.
async function login() {
  const { session, options } = await apiJSON("/api/login/begin", { method: "POST" });
  const publicKey = decodePublicKeyOptions(options.publicKey);
  // PRF eval is a client<->authenticator matter; the server never sees the output.
  publicKey.extensions = { ...publicKey.extensions, prf: { eval: { first: prfEvalInput() } } };
  const cred = await navigator.credentials.get({ publicKey });
  const fin = await apiJSON("/api/login/finish?session=" + encodeURIComponent(session), {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(credentialToJSON(cred)),
  });
  state.token = fin.token;
  state.credId = fin.credential_id;
  return { prf: prfOutputOf(cred), proof: fin.proof, credId: fin.credential_id };
}

// ---- blob I/O -------------------------------------------------------------------

async function fetchBlob() {
  const res = await fetch("/api/blob", { headers: { Authorization: "Bearer " + state.token } });
  if (res.status === 404) return null;
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return {
    bytes: new Uint8Array(await res.arrayBuffer()),
    version: (res.headers.get("ETag") || '"0"').replace(/"/g, ""),
  };
}

async function putBlob(bytes, ifMatchVersion) {
  const res = await fetch("/api/blob", {
    method: "PUT",
    headers: {
      Authorization: "Bearer " + state.token,
      "If-Match": `"${ifMatchVersion}"`,
      "Content-Type": "application/octet-stream",
    },
    body: bytes,
  });
  if (res.status === 409) return null; // caller re-fetches and retries
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return String((await res.json()).version);
}

// saveVault seals the current vault and PUTs it, retrying once on a version
// race (re-fetch, re-apply our object over the merge base, re-seal). The list
// is tiny, so last-writer-wins per entry is fine at this stage.
async function saveVault() {
  for (let attempt = 0; attempt < 2; attempt++) {
    const sealed = await sealBlob(vault.obj, dekKey, vault.keys);
    const v = await putBlob(sealed, vault.version);
    if (v !== null) {
      vault.version = v;
      return;
    }
    const cur = await fetchBlob();
    if (!cur) throw new Error("backup disappeared");
    const opened = await openBlob(cur.bytes, dekKey);
    const merged = new Map(opened.obj.servers.map((s) => [s.url, s]));
    for (const s of vault.obj.servers) merged.set(s.url, s);
    vault = { obj: { ...opened.obj, servers: [...merged.values()] }, keys: opened.keys, version: cur.version };
  }
  throw new Error("could not save after retry");
}

// ---- create ---------------------------------------------------------------------

async function createBackup() {
  setStatus("create-status", "Waiting for your passkey…");
  const { session, options } = await apiJSON("/api/register/begin", { method: "POST" });
  const publicKey = decodePublicKeyOptions(options.publicKey);
  // Ask for PRF at creation. Some authenticators evaluate it right here; the
  // rest only during an assertion (handled below).
  publicKey.extensions = { ...publicKey.extensions, prf: { eval: { first: prfEvalInput() } } };
  const cred = await navigator.credentials.create({ publicKey });
  const ext = cred.getClientExtensionResults();
  if (!ext.prf?.enabled && !ext.prf?.results) {
    setStatus("create-status", "This passkey manager doesn't support the PRF extension, so it can't protect a backup here. Add-device links remain the fallback.", "error");
    return;
  }
  const fin = await apiJSON("/api/register/finish?session=" + encodeURIComponent(session), {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(credentialToJSON(cred)),
  });
  state.token = fin.token;
  state.credId = fin.credential_id;

  let prf = prfOutputOf(cred);
  if (!prf) {
    // The authenticator enabled PRF but didn't evaluate at create time — one
    // assertion gets the output. The challenge is local: PRF eval happens on
    // the authenticator and needs no server verification.
    setStatus("create-status", "One more passkey check to derive your encryption key…");
    const assertion = await navigator.credentials.get({
      publicKey: {
        challenge: crypto.getRandomValues(new Uint8Array(32)),
        allowCredentials: [{ type: "public-key", id: cred.rawId }],
        userVerification: "required",
        extensions: { prf: { eval: { first: prfEvalInput() } } },
      },
    });
    prf = prfOutputOf(assertion);
  }
  if (!prf) throw new Error("no PRF output from this passkey");

  const kek = await kekFromPRF(prf);
  dekKey = await generateDEK();
  state.dek = await exportDEK(dekKey);
  vault = {
    obj: { v: 1, servers: [] },
    keys: { [fin.credential_id]: await wrapDEK(dekKey, kek) },
    version: "0",
  };
  // A pending entry handed over by an instance welcome page (see the
  // postMessage stub below) lands in the very first save.
  if (pendingEntry) { vault.obj.servers.push(pendingEntry); pendingEntry = null; }
  await saveVault();
  setStatus("create-status", "Backup created and protected by your new passkey.", "ok");
  renderVault();
}

// ---- restore ---------------------------------------------------------------------

async function restore() {
  setStatus("restore-status", "Waiting for your passkey…");
  const { prf, credId } = await login();
  const got = await fetchBlob();
  if (!got) {
    setStatus("restore-status", "Signed in, but there's no backup stored yet.", "error");
    return;
  }
  if (!prf) {
    setStatus("restore-status", "Signed in, but this browser didn't return a PRF result, so the backup can't be decrypted here.", "error");
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("restore-status", "This passkey isn't enrolled in the backup's keys.", "error");
    return;
  }
  dekKey = await unwrapDEK(wrapped, kek);
  state.dek = await exportDEK(dekKey);
  const opened = await openBlob(got.bytes, dekKey);
  vault = { obj: opened.obj, keys: opened.keys, version: got.version };
  if (pendingEntry) {
    vault.obj.servers.push(pendingEntry);
    pendingEntry = null;
    await saveVault();
  }
  setStatus("restore-status", "Backup unlocked.", "ok");
  renderVault();
}

function renderVault() {
  $("vault").classList.remove("hidden");
  const list = $("server-list");
  list.textContent = "";
  const servers = vault.obj.servers || [];
  if (!servers.length) {
    const li = document.createElement("li");
    li.textContent = "No servers in this backup yet.";
    list.append(li);
  }
  for (const s of servers) {
    const li = document.createElement("li");
    const name = document.createElement("span");
    name.className = "name";
    name.textContent = s.name || new URL(s.url).host;
    const url = document.createElement("span");
    url.className = "url";
    url.textContent = s.url;
    li.append(name, url);
    list.append(li);
  }
}

// ---- devices ----------------------------------------------------------------------

async function showDevices() {
  if (!state.token) {
    setStatus("devices-status", "Restore (or create) first — the device list needs a signed-in session.", "error");
    return;
  }
  const { devices } = await apiJSON("/api/devices", {
    headers: { Authorization: "Bearer " + state.token },
  });
  const list = $("device-list");
  list.classList.remove("hidden");
  list.textContent = "";
  for (const d of devices) {
    const li = document.createElement("li");
    const meta = document.createElement("div");
    meta.className = "meta";
    meta.textContent = "Device " + d.id.slice(0, 8) + (d.current ? " (this session)" : "");
    const small = document.createElement("small");
    small.textContent = "added " + new Date(d.created_at * 1000).toLocaleDateString() +
      " · last seen " + new Date(d.last_seen * 1000).toLocaleDateString();
    meta.append(small);
    const btn = document.createElement("button");
    btn.textContent = "Revoke";
    btn.addEventListener("click", () => revokeDevice(d.id).catch(fail("devices-status")));
    li.append(meta, btn);
    list.append(li);
  }
  setStatus("devices-status", devices.length ? "" : "No devices.");
}

async function revokeDevice(id) {
  // Destructive: needs a FRESH ceremony, not the link token — a stolen token
  // must never be able to lock you out.
  setStatus("devices-status", "Confirm with your passkey to revoke…");
  const { proof } = await login();
  await api("/api/devices/" + encodeURIComponent(id), {
    method: "DELETE",
    headers: { "X-Ceremony-Proof": proof },
  });
  setStatus("devices-status", "Device revoked.", "ok");
  await showDevices();
}

// ---- add-server form -----------------------------------------------------------------

async function addServer(e) {
  e.preventDefault();
  const url = $("add-url").value.trim();
  const name = $("add-name").value.trim();
  if (!url || !vault) return;
  try { new URL(url); } catch { setStatus("vault-status", "That doesn't look like a URL.", "error"); return; }
  vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
  vault.obj.servers.push(name ? { url, name } : { url });
  setStatus("vault-status", "Saving…");
  await saveVault();
  $("add-url").value = "";
  $("add-name").value = "";
  setStatus("vault-status", "Saved.", "ok");
  renderVault();
}

// ---- postMessage handshake (stub) -------------------------------------------------------
//
// Later, instance welcome pages open this page as a popup and hand over a new
// server entry ({ url, credentials }) via postMessage — client to client, never
// through a server in the clear. Only the receiving half exists yet, feature-
// checked and inert unless we're actually a popup: it parks the entry, and the
// next create/restore folds it into the blob. The instance side isn't built,
// so nothing sends this message today.
let pendingEntry = null;
if (typeof window !== "undefined" && window.opener) {
  window.addEventListener("message", (e) => {
    const d = e.data;
    if (!d || d.type !== "eleven-home-add" || !d.entry || typeof d.entry.url !== "string") return;
    // e.origin is recorded with the entry so the eventual real implementation
    // can enforce that credentials only ever come from their own instance.
    pendingEntry = { ...d.entry, origin: e.origin };
  });
}

// ---- wiring ---------------------------------------------------------------------------

const fail = (id) => (err) => {
  // A dismissed passkey sheet is a user choice, not an error worth shouting about.
  if (err.name === "NotAllowedError") setStatus(id, "Passkey prompt was dismissed.");
  else setStatus(id, err.message || String(err), "error");
};

if (!window.PublicKeyCredential) {
  setStatus("create-status", "This browser doesn't support passkeys.", "error");
  $("create").disabled = true;
  $("restore").disabled = true;
} else {
  $("create").addEventListener("click", () => createBackup().catch(fail("create-status")));
  $("restore").addEventListener("click", () => restore().catch(fail("restore-status")));
}
$("devices").addEventListener("click", () => showDevices().catch(fail("devices-status")));
$("add-form").addEventListener("submit", (e) => addServer(e).catch(fail("vault-status")));

// Rehydrate a same-tab session (e.g. a reload): the DEK and token are still in
// sessionStorage, so the vault can reopen without a ceremony.
if (state.token && state.dek) {
  (async () => {
    try {
      const got = await fetchBlob();
      if (!got) return;
      dekKey = await importDEK(state.dek);
      const opened = await openBlob(got.bytes, dekKey);
      vault = { obj: opened.obj, keys: opened.keys, version: got.version };
      setStatus("restore-status", "Backup unlocked (session).", "ok");
      renderVault();
    } catch { /* token or DEK went stale; the buttons still work */ }
  })();
}
