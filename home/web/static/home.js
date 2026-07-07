// The home landing page: one "Sign in with Eleven" button that unlocks your
// list of spaces, plus a Sign out that forgets this browser's session. All
// crypto is client-side (crypto.js); the WebAuthn ceremonies + blob I/O live in
// backup-core.js. Status renders inline — never a toast.
//
// Home is a sign-in surface only: a new member gets their passkey through the
// join / save-a-space flow (/enroll), not here — so there's no "create an
// account" path to clutter the page. "Sign in" is the friendly name for
// unlocking the encrypted key vault; the server only ever holds opaque
// ciphertext, never a usable key.

import {
  kekFromPRF, exportDEK, importDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import {
  apiJSON, beginLogin, runLogin, fetchBlob, putBlob,
} from "/static/backup-core.js";
import {
  partitionServers, toggleStar, moveInGroup,
} from "/static/serverlist.js";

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
function prefetchLogin() {
  beginLogin().then((v) => { loginBegin = v; }).catch(() => { loginBegin = null; });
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

// ---- sign out -----------------------------------------------------------------

// signOut forgets this browser's session — the link token and DEK held only in
// sessionStorage — and returns to the signed-out landing. It doesn't revoke the
// passkey or touch the backup: signing back in is one tap. (Revoking a device
// is a separate, ceremony-gated action.)
function signOut() {
  sessionStorage.removeItem("home_token");
  sessionStorage.removeItem("home_dek");
  sessionStorage.removeItem("home_cred");
  vault = null;
  dekKey = null;
  $("vault").classList.add("hidden");
  $("space-section").classList.add("hidden");
  $("new-space-result").classList.add("hidden");
  $("spaces").textContent = "";
  $("signed-out").classList.remove("hidden");
  $("reassure").classList.remove("hidden");
  $("signin").disabled = false;
  setStatus("Signed out.", "");
  prefetchLogin(); // ready a fresh ceremony for the next sign-in
}

// ---- spaces list --------------------------------------------------------------

function showVault() {
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  $("vault").classList.remove("hidden");
  if (spacesEnabled) $("space-section").classList.remove("hidden");

  const box = $("spaces");
  box.textContent = "";
  const servers = vault.obj.servers || [];
  if (!servers.length) {
    const p = document.createElement("p");
    p.className = "empty";
    p.textContent = "No spaces saved yet — save one from its chat page and it'll appear here.";
    box.append(p);
    return;
  }
  // Two independently-sorted lists: Starred (→ the app's rail) and the rest
  // (→ a "more" affordance). Headings appear only once something's starred.
  const { starred, others } = partitionServers(servers);
  if (starred.length) {
    box.append(sectionHeading("Starred"), serverList(starred));
    if (others.length) box.append(sectionHeading("More"));
  }
  if (others.length) box.append(serverList(others));
}

function sectionHeading(text) {
  const h = document.createElement("div");
  h.className = "spaces-head";
  h.textContent = text;
  return h;
}

function serverList(group) {
  const ul = document.createElement("ul");
  ul.className = "servers";
  group.forEach((s, i) => ul.append(serverRow(s, i, group.length)));
  return ul;
}

function serverRow(s, idxInGroup, groupLen) {
  const li = document.createElement("li");

  const star = document.createElement("button");
  star.type = "button";
  star.className = "star" + (s.starred ? " on" : "");
  star.textContent = s.starred ? "★" : "☆";
  star.setAttribute("aria-label", s.starred ? "Unstar " + (s.name || s.url) : "Star " + (s.name || s.url));
  star.addEventListener("click", () => { applyServers(toggleStar(vault.obj.servers, s.url)); });

  const main = document.createElement("div");
  main.className = "srv-main";
  const name = document.createElement("a");
  name.className = "name";
  name.href = s.url;
  name.textContent = s.name || new URL(s.url).host;
  const url = document.createElement("span");
  url.className = "url";
  url.textContent = s.url;
  main.append(name, url);

  const moves = document.createElement("div");
  moves.className = "moves";
  const up = moveButton("↑", "Move up", idxInGroup === 0, () => applyServers(moveInGroup(vault.obj.servers, s.url, -1)));
  const down = moveButton("↓", "Move down", idxInGroup === groupLen - 1, () => applyServers(moveInGroup(vault.obj.servers, s.url, +1)));
  moves.append(up, down);

  li.append(star, main, moves);
  return li;
}

function moveButton(glyph, label, disabled, onClick) {
  const b = document.createElement("button");
  b.type = "button";
  b.className = "move";
  b.textContent = glyph;
  b.setAttribute("aria-label", label);
  b.disabled = disabled;
  if (!disabled) b.addEventListener("click", onClick);
  return b;
}

// applyServers swaps in a new servers array (star/reorder returns a fresh one),
// re-renders immediately (optimistic), then persists to the backup in the
// background with inline feedback.
function applyServers(next) {
  vault.obj.servers = next;
  showVault();
  persistVault();
}

async function persistVault() {
  vaultStatus("Saving…", "busy");
  try {
    await saveVault();
    vaultStatus("Saved.", "ok");
  } catch (e) {
    vaultStatus(e.message || "Couldn't save your changes.", "error");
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
  // The request only returns once the server has confirmed the space is live and
  // reachable (see confirmPublicReady), so the link we reveal works on first tap.
  spaceStatus("Building your space and getting it ready…", "busy");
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
  // A cancelled prompt and a missing credential both surface as NotAllowedError,
  // so keep the message neutral. New members get their passkey by joining or
  // saving a space from its chat, not here — no create button to offer.
  if (err && err.name === "NotAllowedError") {
    setStatus("Sign-in was cancelled, or there's no Eleven passkey on this device yet.", "");
  } else {
    setStatus((err && err.message) || String(err), "error");
  }
  $("signin").disabled = false;
  prefetchLogin(); // options were spent — refresh for a retry
};

if (!window.PublicKeyCredential) {
  setStatus("This browser doesn't support passkeys.", "error");
  $("signin").disabled = true;
} else {
  prefetchLogin();
  $("signin").addEventListener("click", () => signIn().catch(onSignInError));
}
$("signout").addEventListener("click", signOut);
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
