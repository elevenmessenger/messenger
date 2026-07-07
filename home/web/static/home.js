// The home page: sign in with a passkey, list your spaces, manage devices.
// (Under the hood a "sign-in" unlocks the encrypted key backup.) All crypto
// is client-side (see crypto.js); the WebAuthn ceremonies + blob I/O live in
// backup-core.js (shared with the enrolment popup). Status and errors always
// render inline in each section — never a floating toast.

import {
  kekFromPRF, generateDEK, exportDEK, importDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import {
  apiJSON, runRegister, runLogin, fetchBlob, putBlob,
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

function setStatus(id, msg, kind) {
  const el = $(id);
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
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

// ---- create -------------------------------------------------------------------

async function createBackup() {
  setStatus("create-status", "Waiting for your passkey…", "busy");
  let reg;
  try {
    reg = await runRegister();
  } catch (e) {
    if (e.message === "no-prf") {
      setStatus("create-status", "This passkey manager doesn't support the PRF extension, so it can't protect a backup here. Add-device links remain the fallback.", "error");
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
  setStatus("create-status", "Your Eleven passkey is ready. Spaces you save will appear here.", "ok");
  renderVault();
}

// ---- restore ------------------------------------------------------------------

async function restore() {
  setStatus("restore-status", "Waiting for your passkey…", "busy");
  const { token, credId, prf } = await runLogin();
  state.token = token;
  state.credId = credId;
  const got = await fetchBlob(token);
  if (!got) {
    setStatus("restore-status", "Signed in, but no spaces are saved to this passkey yet.", "error");
    return;
  }
  if (!prf) {
    setStatus("restore-status", "Signed in, but this browser didn't return a PRF result, so your spaces can't be unlocked here.", "error");
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("restore-status", "This passkey isn't one of this account's keys.", "error");
    return;
  }
  dekKey = await unwrapDEK(wrapped, kek);
  state.dek = await exportDEK(dekKey);
  const opened = await openBlob(got.bytes, dekKey);
  vault = { obj: opened.obj, keys: opened.keys, version: got.version };
  setStatus("restore-status", "Signed in.", "ok");
  renderVault();
}

function renderVault() {
  $("vault").classList.remove("hidden");
  const list = $("server-list");
  list.textContent = "";
  const servers = vault.obj.servers || [];
  if (!servers.length) {
    const li = document.createElement("li");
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

// ---- devices ------------------------------------------------------------------

async function showDevices() {
  if (!state.token) {
    setStatus("devices-status", "Sign in first — the device list needs a signed-in session.", "error");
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
    btn.className = "secondary";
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
  setStatus("devices-status", "Confirm with your passkey to revoke…", "busy");
  const { proof } = await runLogin();
  await apiJSON("/api/devices/" + encodeURIComponent(id), {
    method: "DELETE",
    headers: { "X-Ceremony-Proof": proof },
  });
  setStatus("devices-status", "Device revoked.", "ok");
  await showDevices();
}

// ---- create a new space -------------------------------------------------------

// createSpace asks this home server to provision a brand-new Eleven space for
// the signed-in user (POST /api/spaces, link-token auth), then folds it into
// the backup so restore always finds the way back. The vault must be unlocked:
// that's how we hold the DEK to save the new entry (and the link token to ask).
async function createSpace() {
  if (!vault) {
    setStatus("new-space-status", "Unlock your backup first — your new space is saved into it.", "error");
    return;
  }
  const btn = $("new-space");
  btn.disabled = true; // one space per click — a double-tap would spend quota twice
  setStatus("new-space-status", "Building your space…", "busy");
  try {
    const res = await fetch("/api/spaces", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token },
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) {
      // Structured errors carry a member-facing message (quota, at-capacity).
      setStatus("new-space-status",
        body.message || body.error || `Couldn't create a space (HTTP ${res.status}).`, "error");
      return;
    }
    // Save it into the backup (last-writer-wins per url, like the add form).
    const url = body.url;
    const host = new URL(url).host;
    vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
    vault.obj.servers.push({ url, name: host });
    let saved = true;
    try {
      await saveVault();
    } catch {
      // The space exists even if the backup write raced; say so but still show it.
      saved = false;
    }
    renderVault();
    showNewSpaceResult(host, body.setup_link || url, saved);
    setStatus("new-space-status", "");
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
    ? "This one-time link makes you the keyholder. It's saved in your backup below."
    : "This one-time link makes you the keyholder. Couldn't save it to the backup just now — add it below to be safe.";

  box.append(ready, a, note);
}

// ---- add-server form ----------------------------------------------------------

async function addServer(e) {
  e.preventDefault();
  const url = $("add-url").value.trim();
  const name = $("add-name").value.trim();
  if (!url || !vault) return;
  try { new URL(url); } catch { setStatus("vault-status", "That doesn't look like a URL.", "error"); return; }
  vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
  vault.obj.servers.push(name ? { url, name } : { url });
  setStatus("vault-status", "Saving…", "busy");
  await saveVault();
  $("add-url").value = "";
  $("add-name").value = "";
  setStatus("vault-status", "Saved.", "ok");
  renderVault();
}

// ---- wiring -------------------------------------------------------------------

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
$("new-space").addEventListener("click", () => createSpace().catch(fail("new-space-status")));

// Show the "create a space" section only where this home server offers it —
// other people run their own home servers without a provisioner.
apiJSON("/api/features")
  .then((f) => { if (f.spaces) $("space-section").classList.remove("hidden"); })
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
      setStatus("restore-status", "Signed in (this session).", "ok");
      renderVault();
    } catch { /* token or DEK went stale; the buttons still work */ }
  })();
}
