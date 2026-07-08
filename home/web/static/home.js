// The home landing page: one "Sign in" button that unlocks your list of
// spaces, plus a Sign out that forgets this browser's session. All crypto is
// client-side (crypto.js); the WebAuthn ceremonies + blob I/O live in
// backup-core.js. Status renders inline — never a toast.
//
// Sign-in comes first, always. Only after a FAILED sign-in does the page offer
// to create a passkey (the #newhere panel): a cancelled prompt and a missing
// credential are deliberately indistinguishable (NotAllowedError either way),
// so the panel steers a returning user back to Sign in — one vault opens every
// space, and a duplicate empty vault would shadow the real one — while giving
// someone genuinely new the create path. "Sign in" is the friendly name for
// unlocking the encrypted key vault; the server only ever holds opaque
// ciphertext, never a usable key.

import {
  kekFromPRF, generateDEK, exportDEK, importDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import {
  apiJSON, beginLogin, beginRegister, runLogin, runRegister, fetchBlob, putBlob,
} from "/static/backup-core.js";
import {
  partitionServers, toggleStar, moveInGroup, orderServers, filterServers,
} from "/static/serverlist.js";
import { mountFader } from "/static/fader.js";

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
let registerBegin = null;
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
  setStatus(""); // "Signed in" is obvious — the list appearing says it
  showVault();
}

// ---- create a sign-in (the #newhere panel's action) ----------------------------

// createPasskey registers a brand-new passkey and starts an empty vault under
// it, then lands in the (empty) spaces list like any sign-in. Reached only via
// the after-failure panel — sign-in is always tried first (see the header note).
async function createPasskey() {
  const btn = $("create-passkey");
  btn.disabled = true;
  setStatus("Waiting for your passkey…", "busy");
  let reg;
  try {
    reg = await runRegister(registerBegin);
  } catch (e) {
    registerBegin = null;
    prefetchRegister(); // options were spent — refresh for a retry
    if (e.message === "no-prf") {
      setStatus("This passkey manager can't protect your sign-in here (no PRF support). You can still use add-device links to move between devices.", "error");
      btn.disabled = false;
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
  btn.disabled = false;
  setStatus("Your sign-in is ready — next time it's one tap.", "ok");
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
  $("create").classList.add("hidden");
  $("remove").classList.add("hidden");
  removing = null;
  $("spaces").textContent = "";
  $("signed-out").classList.remove("hidden");
  $("newhere").classList.add("hidden"); // fresh signed-out state, no stale panel
  $("reassure").classList.remove("hidden");
  $("signin").disabled = false;
  setStatus("Signed out.", "");
  prefetchLogin(); // ready a fresh ceremony for the next sign-in
}

// ---- spaces list --------------------------------------------------------------

// Creating a space is gated to existing members: only offered once you already
// have at least one saved space. Mirrors (and stays ahead of) the home server's
// blob-existence gate on POST /api/spaces, so creation stays invite-gated — not
// open to the world — rather than surfacing a button that 403s.
function canCreateSpace() {
  return spacesEnabled && !!(vault && (vault.obj.servers || []).length);
}

function showVault() {
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  $("create").classList.add("hidden");
  $("vault").classList.remove("hidden");
  $("open-create").classList.toggle("hidden", !canCreateSpace()); // the + to create

  const box = $("spaces");
  box.textContent = "";
  const all = vault.obj.servers || [];
  if (!all.length) {
    $("space-search").classList.add("hidden");
    box.append(emptyLine("No spaces saved yet — save one from its chat page and it'll appear here."));
    return;
  }

  // Fuzzy search filters both lists. It only appears once there's enough to sift
  // through; while a query is active, reordering is off (dragging a filtered
  // subset would be ambiguous) so the grips are hidden.
  const search = $("space-search");
  search.classList.toggle("hidden", all.length < 4);
  const query = search.classList.contains("hidden") ? "" : search.value.trim();
  const servers = query ? filterServers(all, query) : all;
  if (!servers.length) {
    box.append(emptyLine("No spaces match “" + query + "”."));
    return;
  }
  const sortable = !query;

  // Two independently-sorted lists: Starred (→ the app's rail) and the rest
  // (→ a "more" affordance). Headings appear only once something's starred.
  const { starred, others } = partitionServers(servers);
  if (starred.length) {
    box.append(sectionHeading("Starred"), serverList(starred, sortable));
    if (others.length) box.append(sectionHeading("More"));
  }
  if (others.length) box.append(serverList(others, sortable));
}

function emptyLine(text) {
  const p = document.createElement("p");
  p.className = "empty";
  p.textContent = text;
  return p;
}

function sectionHeading(text) {
  const h = document.createElement("div");
  h.className = "spaces-head";
  h.textContent = text;
  return h;
}

function serverList(group, sortable) {
  const ul = document.createElement("ul");
  ul.className = "servers";
  for (const s of group) ul.append(serverRow(s, sortable));
  return ul;
}

// A quiet 6-dot grip (static, in-code SVG — safe for innerHTML). iOS-style, it
// lives on the right so the star stays the left anchor; it surfaces on hover.
const X_SVG =
  '<svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">' +
  '<path d="M4 4l8 8M12 4l-8 8" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>';

const GRIP_SVG =
  '<svg viewBox="0 0 10 16" width="10" height="16" aria-hidden="true">' +
  '<circle cx="2" cy="3" r="1.25"/><circle cx="8" cy="3" r="1.25"/>' +
  '<circle cx="2" cy="8" r="1.25"/><circle cx="8" cy="8" r="1.25"/>' +
  '<circle cx="2" cy="13" r="1.25"/><circle cx="8" cy="13" r="1.25"/></svg>';

function serverRow(s, sortable) {
  const li = document.createElement("li");
  li.dataset.url = s.url;

  const star = document.createElement("button");
  star.type = "button";
  star.className = "star" + (s.starred ? " on" : "");
  star.textContent = s.starred ? "★" : "☆";
  star.setAttribute("aria-label", (s.starred ? "Unstar " : "Star ") + (s.name || s.url));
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

  li.append(star, main);

  // Manage/remove: an × that reveals on hover (like the grip) and opens the
  // manage screen — where "remove from list" and the stern delete live.
  const rm = document.createElement("button");
  rm.type = "button";
  rm.className = "row-remove";
  rm.setAttribute("aria-label", "Remove " + (s.name || s.url) + "…");
  rm.innerHTML = X_SVG;
  rm.addEventListener("click", () => openRemove(s));
  li.append(rm);

  // The drag handle: grab to reorder (pointer), or ↑/↓ when focused (keyboard) —
  // the a11y reorder fallback. Omitted while a search filter is active (you can't
  // meaningfully reorder a filtered subset).
  if (sortable) {
    const handle = document.createElement("button");
    handle.type = "button";
    handle.className = "drag-handle";
    handle.setAttribute("aria-label", "Reorder " + (s.name || s.url));
    handle.innerHTML = GRIP_SVG;
    handle.addEventListener("pointerdown", (e) => startDrag(e, li));
    handle.addEventListener("keydown", (e) => {
      const dir = e.key === "ArrowUp" ? -1 : e.key === "ArrowDown" ? 1 : 0;
      if (!dir) return;
      e.preventDefault();
      applyServers(moveInGroup(vault.obj.servers, s.url, dir));
      focusHandle(s.url); // re-render dropped focus; put it back on the moved row
    });
    li.append(handle);
  }

  return li;
}

function focusHandle(url) {
  for (const li of $("spaces").querySelectorAll("li")) {
    if (li.dataset.url === url) { li.querySelector(".drag-handle")?.focus(); return; }
  }
}

// ---- drag to reorder ----------------------------------------------------------
// Pointer-based (mouse + touch): the grabbed row lifts and follows the pointer
// while its siblings slide aside (FLIP). Drag is confined to its own list, so the
// Starred and other lists sort independently; the star toggle moves rows between
// them. prefers-reduced-motion drops the slide + settle animations.

let drag = null;

function startDrag(e, li) {
  if (e.pointerType === "mouse" && e.button !== 0) return;
  e.preventDefault();
  const handle = e.currentTarget;
  const rect = li.getBoundingClientRect();
  drag = { li, ul: li.parentElement, handle, pointerId: e.pointerId, grab: e.clientY - rect.top, moved: false };
  handle.setPointerCapture(e.pointerId);
  li.classList.add("dragging");
  handle.addEventListener("pointermove", onDragMove);
  handle.addEventListener("pointerup", endDrag);
  handle.addEventListener("pointercancel", endDrag);
}

function onDragMove(e) {
  if (!drag) return;
  drag.moved = true;
  const { li, ul } = drag;
  // Which sibling should we sit above? The first whose midpoint is below us.
  let ref = null;
  for (const r of ul.children) {
    if (r === li || r.tagName !== "LI") continue;
    const rc = r.getBoundingClientRect();
    if (e.clientY < rc.top + rc.height / 2) { ref = r; break; }
  }
  const changes = ref ? li.nextElementSibling !== ref : ul.lastElementChild !== li;
  if (changes) flipReorder(ul, li, () => (ref ? ul.insertBefore(li, ref) : ul.append(li)));
  // Glue the lifted row under the pointer (clear transform first to read its
  // natural post-reorder position).
  li.style.transition = "none";
  li.style.transform = "";
  const top = li.getBoundingClientRect().top;
  li.style.transform = "translateY(" + (e.clientY - drag.grab - top) + "px)";
}

function endDrag() {
  if (!drag) return;
  const { li, handle, pointerId, moved } = drag;
  handle.releasePointerCapture?.(pointerId);
  handle.removeEventListener("pointermove", onDragMove);
  handle.removeEventListener("pointerup", endDrag);
  handle.removeEventListener("pointercancel", endDrag);
  li.style.transition = reducedMotion() ? "none" : "transform 160ms ease";
  li.style.transform = ""; // settle back into the slot the finger left it in
  li.classList.remove("dragging");
  drag = null;
  if (moved) commitOrder();
}

// flipReorder runs `mutate` (the DOM reorder) and animates every row it displaced
// from its old position to its new one — the "slide aside" that makes the reorder
// read as physical rather than a jump. The dragged row is excluded (it's glued to
// the pointer separately).
function flipReorder(ul, exclude, mutate) {
  if (reducedMotion()) { mutate(); return; }
  const rows = [...ul.children].filter((el) => el.tagName === "LI" && el !== exclude);
  const before = new Map(rows.map((el) => [el, el.getBoundingClientRect().top]));
  mutate();
  for (const el of rows) {
    const dy = before.get(el) - el.getBoundingClientRect().top;
    if (!dy) continue;
    el.style.transition = "none";
    el.style.transform = "translateY(" + dy + "px)";
    requestAnimationFrame(() => {
      el.style.transition = "transform 160ms ease";
      el.style.transform = "";
    });
  }
}

// commitOrder reads the on-screen order back into the vault and saves — only if it
// actually changed (a grab-without-move shouldn't write).
function commitOrder() {
  const order = [];
  for (const ul of $("spaces").querySelectorAll("ul.servers")) {
    for (const li of ul.querySelectorAll("li")) order.push(li.dataset.url);
  }
  const cur = vault.obj.servers || [];
  const next = orderServers(cur, order);
  if (next.length === cur.length && next.every((s, i) => s.url === cur[i].url)) return;
  vault.obj.servers = next;
  persistVault();
}

function reducedMotion() {
  return matchMedia("(prefers-reduced-motion: reduce)").matches;
}

// applyServers swaps in a new servers array (star/keyboard-move returns a fresh
// one), re-renders immediately (optimistic), then persists in the background.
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

// requestSpace is the real create call, fired by the fader the moment it snaps
// to eleven: POST /api/spaces (link-token auth) — it returns only once the
// server has confirmed the space is live and reachable, so the fader's build
// phase IS the wait — then fold the new space into the vault so sign-in always
// finds the way back. Throws a member-facing Error for the fader's error path.
async function requestSpace() {
  if (!vault) throw new Error("Sign in first — your new space is saved into your account.");
  const res = await fetch("/api/spaces", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token },
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) {
    // Structured errors carry a member-facing message (quota, at-capacity).
    throw new Error(body.message || body.error || `Couldn't create a space (HTTP ${res.status}).`);
  }
  const url = body.url;
  const host = new URL(url).host;
  vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
  vault.obj.servers.push({ url, name: host });
  try {
    await saveVault();
  } catch {
    // The space exists even if the vault save raced — still confirm it; the
    // entry lands on the next successful save.
  }
  return { host, setupLink: body.setup_link };
}

// A checkmark for the single-serve confirmation (static, in-code SVG).
const CHECK_SVG =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 13l4 4L19 7"/></svg>';

// showNewSpaceResult fills the confirmation pane inside the create screen: a
// sealed check, the new space's name, and the one-time setup link (the admin
// flow — never the bare instance URL). The Done button is static in the markup.
function showNewSpaceResult(host, setupLink) {
  const body = $("new-space-body");
  body.textContent = "";

  const check = document.createElement("div");
  check.className = "ok-check";
  check.innerHTML = CHECK_SVG;

  const title = document.createElement("p");
  title.className = "created-name";
  title.textContent = "Your space is ready";

  const hostLine = document.createElement("p");
  hostLine.className = "sub";
  hostLine.textContent = host;
  body.append(check, title, hostLine);

  if (setupLink) {
    const a = document.createElement("a");
    a.className = "btn-link";
    // ?src=home tells the space's setup flow this person already holds an
    // Eleven sign-in, so its key step says "add to your passkey" instead of
    // pitching passkeys from scratch. Query param, not fragment: the secret
    // stays alone in the fragment. (Query never carries anything sensitive.)
    a.href = setupLink.replace("/join/setup#", "/join/setup?src=home#");
    // Same tab, not a new one: setting up a space is where you're headed next,
    // and you'll come back here (to your list) once it's done — no reason to
    // strand this page behind a second tab.
    a.textContent = "Set up your space →";
    const note = document.createElement("p");
    note.className = "sub";
    note.style.marginTop = "12px";
    note.textContent = "This one-time link is only for you.";
    body.append(a, note);
  } else {
    // No setup link (mint failed) — deliberately not the bare instance URL, which
    // lands on a signed-out card rather than the admin flow.
    const note = document.createElement("p");
    note.className = "sub";
    note.textContent = "The setup link couldn't be created just now — head back and create again.";
    body.append(note);
  }

  $("create-back").classList.add("hidden"); // the confirmation's Done is the way out
  $("new-space-result").classList.remove("hidden");
}

// ---- create-screen navigation -------------------------------------------------

// The fader mounts once (it builds its scale + meter into the DOM) and is
// reset/started per visit; stop() parks its loop and clears the stage canvas.
let fader = null;
function ensureFader() {
  if (fader) return fader;
  fader = mountFader({
    fader: $("fader"),
    meter: $("fader-meter"),
    shakeEl: document.querySelector("main.card"),
    canvas: $("stage-dust"),
    pitch: $("create-pitch"),
    building: $("create-building"),
    // The back link hides the moment the snap fires — the create is in flight
    // and can't be cancelled; error/ready each restore a way out.
    onEleven: () => {
      $("create-back").classList.add("hidden");
      return requestSpace();
    },
    onReady: (r) => showNewSpaceResult(r.host, r.setupLink),
    onError: (err) => {
      $("create-back").classList.remove("hidden");
      spaceStatus((err && err.message) || String(err), "error");
    },
  });
  return fader;
}

function openCreate() {
  $("new-space-result").classList.add("hidden");
  $("create-back").classList.remove("hidden");
  spaceStatus("");
  $("vault").classList.add("hidden");
  $("create").classList.remove("hidden");
  const f = ensureFader();
  f.reset();
  f.start();
}

function closeCreate() {
  fader?.stop();
  $("create").classList.add("hidden");
  showVault(); // reveals the list again, now including any newly created space
}

// ---- manage / remove / delete a space -------------------------------------------

// removing is the entry being managed on the #remove screen.
let removing = null;

function removeStatus(msg, kind) {
  const el = $("remove-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// openRemove shows the manage screen for one saved space: "remove from list"
// always; the stern delete only if this account created the space (checked
// against the provisioner's ledger via GET /api/spaces — the server enforces
// the same ownership on the actual delete, this just decides what to offer).
function openRemove(s) {
  removing = s;
  const host = (() => { try { return new URL(s.url).host; } catch { return s.url; } })();
  $("remove-title").textContent = s.name || host;
  $("remove-host").textContent = s.url;
  $("remove-main").classList.remove("hidden");
  $("delete-stern").classList.add("hidden");
  $("danger-zone").classList.add("hidden");
  removeStatus("");
  $("vault").classList.add("hidden");
  $("remove").classList.remove("hidden");
  if (spacesEnabled) {
    apiJSON("/api/spaces", { headers: { Authorization: "Bearer " + state.token } })
      .then((r) => {
        const mine = (r.spaces || []).some((sp) => sp.host === host);
        if (mine && removing === s) $("danger-zone").classList.remove("hidden");
      })
      .catch(() => { /* can't confirm ownership — don't offer deletion */ });
  }
}

function closeRemove() {
  removing = null;
  $("remove").classList.add("hidden");
  showVault();
}

// removeFromList drops the entry from the vault — the light action. The space
// itself keeps running; an invite/add-device link is the way back in.
async function removeFromList() {
  if (!removing) return;
  vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== removing.url);
  removeStatus("Removing…", "busy");
  try {
    await saveVault();
    closeRemove();
    vaultStatus("Removed from your list.", "ok");
  } catch (e) {
    removeStatus(e.message || "Couldn't save the change.", "error");
  }
}

// The stern step: type the space's address to arm the button, then a FRESH
// passkey ceremony (Face ID) authorises the deletion — a link token alone can
// never destroy a space. The server re-checks ownership against the ledger.
function openDelete() {
  const host = (() => { try { return new URL(removing.url).host; } catch { return removing.url; } })();
  $("stern-host").textContent = host;
  $("delete-arm").value = "";
  $("delete-arm").placeholder = host;
  $("delete-forever").disabled = true;
  $("remove-main").classList.add("hidden");
  $("delete-stern").classList.remove("hidden");
  removeStatus("");
  prefetchLogin(); // the ceremony ahead needs fresh options (Safari gesture rule)
}

async function deleteForever() {
  if (!removing) return;
  const host = $("stern-host").textContent;
  const btn = $("delete-forever");
  btn.disabled = true;
  removeStatus("Confirm with your passkey…", "busy");
  let proof;
  try {
    ({ proof } = await runLogin(loginBegin));
  } catch (e) {
    prefetchLogin();
    removeStatus(e.name === "NotAllowedError" ? "Passkey prompt was dismissed." : (e.message || String(e)), "error");
    btn.disabled = false;
    return;
  }
  removeStatus("Deleting the space…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host), {
      method: "DELETE",
      headers: { "X-Ceremony-Proof": proof },
    });
    const body = await res.json().catch(() => ({}));
    // 404 = not in the ledger (already gone / not yours) — treat "already gone"
    // as done; the list entry goes either way.
    if (!res.ok && res.status !== 404) {
      throw new Error(body.message || body.error || `Couldn't delete (HTTP ${res.status}).`);
    }
    vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== removing.url);
    try { await saveVault(); } catch { /* the space is gone; the entry retries next save */ }
    closeRemove();
    vaultStatus("Space deleted.", "ok");
  } catch (e) {
    removeStatus(e.message || String(e), "error");
    btn.disabled = false;
  }
}

// ---- wiring -------------------------------------------------------------------

const onSignInError = (err) => {
  // A cancelled prompt and a missing credential both surface as NotAllowedError,
  // deliberately. The #newhere panel handles both readings — it steers returning
  // users back to Sign in and offers create to the genuinely new — so it carries
  // the whole message and the status line stays quiet.
  if (err && err.name === "NotAllowedError") {
    setStatus("");
    $("newhere").classList.remove("hidden");
    prefetchRegister(); // ready the create ceremony in case they're new
  } else {
    setStatus((err && err.message) || String(err), "error");
  }
  $("signin").disabled = false;
  prefetchLogin(); // options were spent — refresh for a retry
};

const onCreatePasskeyError = (err) => {
  if (err && err.name === "NotAllowedError") setStatus("Passkey prompt was dismissed.", "");
  else setStatus((err && err.message) || String(err), "error");
  $("create-passkey").disabled = false;
};

if (!window.PublicKeyCredential) {
  setStatus("This browser doesn't support passkeys.", "error");
  $("signin").disabled = true;
} else {
  prefetchLogin();
  $("signin").addEventListener("click", () => signIn().catch(onSignInError));
  $("create-passkey").addEventListener("click", () => createPasskey().catch(onCreatePasskeyError));
}
$("signout").addEventListener("click", signOut);
$("open-create").addEventListener("click", openCreate);
$("create-back").addEventListener("click", closeCreate);
$("create-done").addEventListener("click", closeCreate);
// (Creating a space is the fader now — mounted in openCreate; see fader.js.)
$("remove-back").addEventListener("click", closeRemove);
$("remove-from-list").addEventListener("click", removeFromList);
$("open-delete").addEventListener("click", openDelete);
$("delete-cancel").addEventListener("click", () => {
  $("delete-stern").classList.add("hidden");
  $("remove-main").classList.remove("hidden");
  removeStatus("");
});
// The typed address arms the delete — exact match only.
$("delete-arm").addEventListener("input", () => {
  $("delete-forever").disabled = $("delete-arm").value.trim() !== $("stern-host").textContent;
});
$("delete-forever").addEventListener("click", deleteForever);
// Live fuzzy filter: re-render the (unlocked) list on each keystroke. The input
// lives outside #spaces, so re-rendering the lists never steals its focus.
$("space-search").addEventListener("input", () => { if (vault) showVault(); });

// Learn whether this home server offers self-serve space creation, and reveal
// the + on the list if it does (and we're already signed in — session rehydrate).
apiJSON("/api/features")
  .then((f) => {
    spacesEnabled = !!f.spaces;
    if (vault) $("open-create").classList.toggle("hidden", !canCreateSpace());
  })
  .catch(() => { /* older home server without the endpoint: leave the + hidden */ });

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
      setStatus("");
      showVault();
    } catch { /* token or DEK went stale; the button still works */ }
  })();
}
