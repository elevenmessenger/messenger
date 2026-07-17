// The home landing page: "Sign in" unlocks your list of spaces, plus a Sign
// out that forgets this browser's session. All crypto is client-side
// (crypto.js); the WebAuthn ceremonies + blob I/O live in backup-core.js.
// Status renders inline — never a toast.
//
// Both intents are visible up front: Sign in (primary) and, quieter beneath a
// divider, Create your sign-in for someone genuinely new — nobody has to fail
// a ceremony to find their path. Sign-in still leads: a cancelled prompt and a
// missing credential are deliberately indistinguishable (NotAllowedError
// either way), so a failed sign-in reveals the #newhere explainer steering a
// returning user back to Sign in — one sign-in opens every space, and a
// duplicate empty account would shadow the real one — while pointing someone
// genuinely new at Create. "Sign in" is the friendly name for unlocking the
// encrypted key vault; the server only ever holds opaque ciphertext, never a
// usable key.

import {
  kekFromPRF, generateDEK, exportDEK, importDEK, wrapDEK, unwrapDEK,
  sealBlob, unpackBlob, openBlob,
} from "/static/crypto.js";
import {
  apiJSON, beginLogin, beginRegister, runLogin, runRegister, fetchBlob, putBlob,
} from "/static/backup-core.js";
import { friendlyCeremonyError, formatCeremonyError } from "/static/ceremony-errors.js";
import {
  partitionServers, partitionArchived, setArchived, spaceRestoreURL,
  toggleStar, moveInGroup, orderServers, filterServers, soleAdminHold,
  addTombstone, clearTombstone, mergeRemoved,
  refreshableServers, applyGroupName, setCustomName,
} from "/static/serverlist.js";
import { mountFader } from "/static/fader.js";
import { startHomeLoader, finishHomeLoader } from "/static/bootscene.js";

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
function archiveStatus(msg, kind) {
  const el = $("archive-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// hostOf is the display host for a saved url, tolerant of a non-URL value.
function hostOf(url) { try { return new URL(url).host; } catch { return url || ""; } }
function labelOf(s) { return s.name || hostOf(s.url); }

// fmtBytes renders a storage reading for members: decimal units (matching how
// storage is priced), one decimal for GB, whole numbers below.
function fmtBytes(n) {
  if (n >= 1e9) return (n / 1e9).toFixed(1).replace(/\.0$/, "") + " GB";
  if (n >= 1e6) return Math.round(n / 1e6) + " MB";
  return "<1 MB";
}

// Whether this home server offers self-serve space creation (set from
// /api/features). The create-a-space controls only appear when it's both
// enabled here and you're signed in.
let spacesEnabled = false;
// provisioned: host → row from GET /api/spaces — which listed spaces THIS
// account created, plus their entitlement. billingEnabled mirrors the
// provisioner's flag; both drive the quiet Upgrade affordance + Supporter
// badge. null = not fetched yet (fetched lazily, once per sign-in).
let provisioned = null;
let billingEnabled = false;
let billingTiers = []; // the provisioner's price book: [{key, name, label}]
// A checkout round trip lands back here with ?upgraded=<host>; consumed (once)
// by the first showVault after return.
let upgradedHost = new URLSearchParams(location.search).get("upgraded") || "";
if (upgradedHost) history.replaceState(null, "", location.pathname + location.hash);
// A space's own menu deep-links here as #upgrade=<host>; consumed once the
// provisioner ledger is in hand (before sign-in it just waits in the fragment).
let upgradeLinkHost = ((location.hash.match(/^#upgrade=([A-Za-z0-9.-]+)$/) || [])[1] || "").toLowerCase();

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
    // Tombstones union newest-per-url, except where OUR list still holds the
    // entry — this page's list is the user's current intent, so a removal that
    // raced in from elsewhere loses to it (and an entry we just deleted here
    // keeps its tombstone and wins over the other writer's copy).
    const removed = mergeRemoved(opened.obj.removed, vault.obj.removed)
      .filter((t) => !vault.obj.servers.some((s) => s.url === t.url));
    const obj = {
      ...opened.obj,
      servers: [...merged.values()].filter((s) => !removed.some((t) => t.url === s.url)),
    };
    if (removed.length) obj.removed = removed; else delete obj.removed;
    vault = { obj, keys: opened.keys, version: cur.version };
  }
  throw new Error("could not save after retry");
}

// ---- sign in ------------------------------------------------------------------

// Both signed-out buttons disable together while either ceremony runs — a
// second WebAuthn request would only cancel the sheet that's already up.
function setSignedOutBusy(busy) {
  $("signin").disabled = busy;
  $("create-passkey").disabled = busy;
}

async function signIn() {
  setSignedOutBusy(true);
  setStatus("Confirming it’s you…", "busy");
  const { token, credId, prf } = await runLogin(loginBegin);
  state.token = token;
  state.credId = credId;
  const got = await fetchBlob(token);
  if (!got) {
    setStatus("Signed in, but no spaces are saved to this sign-in yet.", "error");
    setSignedOutBusy(false);
    return;
  }
  if (!prf) {
    setStatus("Signed in, but this browser didn't return a PRF result, so your spaces can't be unlocked here.", "error");
    setSignedOutBusy(false);
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("That sign-in can't unlock these spaces.", "error");
    setSignedOutBusy(false);
    return;
  }
  dekKey = await unwrapDEK(wrapped, kek);
  state.dek = await exportDEK(dekKey);
  const opened = await openBlob(got.bytes, dekKey);
  vault = { obj: opened.obj, keys: opened.keys, version: got.version };
  setStatus(""); // "Signed in" is obvious — the list appearing says it
  showVault();
  refreshServerNames();
}

// ---- create a sign-in (the up-front "Create your sign-in" action) --------------

// createPasskey registers a brand-new passkey and starts an empty vault under
// it, then lands in the (empty) spaces list like any sign-in. Reached from the
// up-front create button — quieter than Sign in, but never hidden behind a
// failed ceremony (see the header note).
async function createPasskey() {
  setSignedOutBusy(true);
  setStatus("Creating your sign-in…", "busy");
  let reg;
  try {
    reg = await runRegister(registerBegin);
  } catch (e) {
    registerBegin = null;
    prefetchRegister(); // options were spent — refresh for a retry
    if (e.message === "no-prf") {
      setStatus("This device can't protect your sign-in here (no PRF support). You can still use add-device links to move between devices.", "error");
      setSignedOutBusy(false);
      return;
    }
    throw e;
  }
  state.token = reg.token;
  state.credId = reg.credId;

  const kek = await kekFromPRF(reg.prf);
  dekKey = await generateDEK();
  state.dek = await exportDEK(dekKey);
  // Deliberately NOT persisted: no blob is written until the first space is
  // enrolled (enroll.js starts one under this passkey). Blob-existence is the
  // server's creation-eligibility gate — "has at least one space" — and an
  // empty vault saved here would quietly turn every fresh passkey into an
  // eligible account (the + stays hidden, but the API wouldn't 403).
  vault = {
    obj: { v: 1, servers: [] },
    keys: { [reg.credId]: await wrapDEK(dekKey, kek) },
    version: "0",
  };
  setSignedOutBusy(false);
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
  provisioned = null; // the ledger read is per-sign-in
  $("vault").classList.add("hidden");
  $("create").classList.add("hidden");
  $("upgrade").classList.add("hidden");
  $("archive").classList.add("hidden");
  archiving = null;
  clearUndo();
  $("spaces").textContent = "";
  $("signed-out").classList.remove("hidden");
  $("newhere").classList.add("hidden"); // fresh signed-out state, no stale explainer
  $("reassure").classList.remove("hidden");
  setSignedOutBusy(false);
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
  $("archive").classList.add("hidden");
  $("vault").classList.remove("hidden");
  $("open-create").classList.toggle("hidden", !canCreateSpace()); // the + to create

  const box = $("spaces");
  box.textContent = "";

  // Archived spaces are pulled out first — hidden from the main list, reachable
  // through the "Archived (N)" affordance at the foot.
  const { active, archived } = partitionArchived(vault.obj.servers || []);

  // A just-archived space leaves an inline "Archived · Undo" banner (never a
  // floating toast); it survives re-renders and auto-clears on a timer.
  if (pendingUndo) box.append(undoBanner());

  // Fuzzy search filters the active lists. It only appears once there's enough
  // to sift through; while a query is active, reordering is off (dragging a
  // filtered subset would be ambiguous) so the grips are hidden.
  const search = $("space-search");
  search.classList.toggle("hidden", active.length < 4);
  const query = search.classList.contains("hidden") ? "" : search.value.trim();

  if (!active.length) {
    box.append(emptyLine(archived.length
      ? "All your spaces are archived — open the archive to bring one back."
      : "No spaces saved yet — save one from its chat page and it'll appear here."));
  } else {
    const servers = query ? filterServers(active, query) : active;
    if (!servers.length) {
      box.append(emptyLine("No spaces match “" + query + "”."));
    } else {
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
  }

  if (archived.length) box.append(archivedButton(archived.length));

  // The ledger read behind the Upgrade affordance — lazy, once per sign-in.
  if (spacesEnabled && provisioned === null && state.token) refreshProvisioned();

  // Back from a completed checkout: thank inline, then re-read the ledger a few
  // seconds later — the webhook that flips the badge can lag the redirect.
  if (upgradedHost) {
    vaultStatus("Payment received — " + upgradedHost + " is upgraded. Thank you!", "ok");
    upgradedHost = "";
    setTimeout(() => { provisioned = null; if (vault && !$("vault").classList.contains("hidden")) showVault(); }, 5000);
  }
}

// refreshProvisioned learns which spaces this account created and their
// entitlement (the provisioner's ledger, via home). No answer just means no
// Upgrade affordance — the list renders fine without it.
function refreshProvisioned() {
  provisioned = {}; // in flight — re-renders don't refetch
  apiJSON("/api/spaces", { headers: { Authorization: "Bearer " + state.token } })
    .then((r) => {
      billingTiers = (r.billing && r.billing.tiers) || [];
      billingEnabled = billingTiers.length > 0;
      provisioned = {};
      for (const sp of r.spaces || []) provisioned[sp.host] = sp;
      if (vault && !$("vault").classList.contains("hidden")) showVault();
      consumeUpgradeLink();
    })
    .catch(() => { /* ledger unreachable — render without the affordance */ });
}

// consumeUpgradeLink honours a #upgrade=<host> deep link (the space menu's
// Upgrade entry) once the ledger is in: opens the tier picker for that space
// if it's this account's and still free. Cleared either way, so a stale
// fragment can't re-fire the sheet on later renders.
function consumeUpgradeLink() {
  if (!upgradeLinkHost || !vault) return;
  const target = upgradeLinkHost;
  upgradeLinkHost = "";
  history.replaceState(null, "", location.pathname + location.search);
  const s = (vault.obj.servers || []).find((sv) => {
    try { return new URL(sv.url).host.toLowerCase() === target; } catch { return false; }
  });
  const ledger = provisioned && provisioned[target];
  if (s && ledger && ledger.entitlement !== "paid") openUpgrade(s);
}

// ---- archive: undo banner + entry point --------------------------------------
// pendingUndo holds the pre-archive servers snapshot so a single tap fully
// restores the entry (its star + exact position), not just the archived flag.
let pendingUndo = null; // { name, prev } | null
let undoTimer = 0;

function clearUndo() {
  if (undoTimer) { clearTimeout(undoTimer); undoTimer = 0; }
  pendingUndo = null;
}

function undoBanner() {
  const p = document.createElement("p");
  p.className = "undo-note";
  const span = document.createElement("span");
  span.textContent = "Archived " + pendingUndo.name + ". ";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "linkish";
  btn.textContent = "Undo";
  btn.addEventListener("click", undoArchive);
  p.append(span, btn);
  return p;
}

// A muted archive-box glyph (static, in-code SVG — safe for innerHTML), matching
// the quiet grip: a lidded box with a handle slot.
const ARCHIVE_SVG =
  '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" ' +
  'stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">' +
  '<rect x="2" y="2.5" width="12" height="3" rx="0.8"/>' +
  '<path d="M3 5.5v7a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1v-7"/>' +
  '<path d="M6.3 8.3h3.4"/></svg>';

// A quiet pencil glyph (rename) and its confirm/cancel pair — all 14x14 to
// match the archive icon's footprint.
const PENCIL_SVG =
  '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" ' +
  'stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">' +
  '<path d="M11.4 2.3a1.5 1.5 0 0 1 2.1 2.1L5.6 12.3l-3 .8.8-3Z"/><path d="M9.9 3.8l2.1 2.1"/></svg>';
const TICK_SVG =
  '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" ' +
  'stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
  '<path d="M3 8.5l3.2 3.2L13 4.5"/></svg>';
const XMARK_SVG =
  '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" ' +
  'stroke="currentColor" stroke-width="2" stroke-linecap="round">' +
  '<path d="M4 4l8 8M12 4l-8 8"/></svg>';

// The foot-of-list button that opens the archive; shown only when something's in
// it. The count keeps the archive discoverable without cluttering the main list.
function archivedButton(n) {
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "archived-open";
  btn.addEventListener("click", openArchive);
  const label = document.createElement("span");
  label.innerHTML = ARCHIVE_SVG;
  const text = document.createElement("span");
  text.textContent = "Archived (" + n + ")";
  label.append(text);
  const chev = document.createElement("span");
  chev.className = "chev";
  chev.setAttribute("aria-hidden", "true");
  chev.textContent = "›";
  btn.append(label, chev);
  return btn;
}

function archiveSpace(s) {
  clearUndo();
  const prev = vault.obj.servers;
  pendingUndo = { name: labelOf(s), prev }; // set before applyServers so the banner renders
  undoTimer = setTimeout(() => { pendingUndo = null; if (vault) showVault(); }, 8000);
  applyServers(setArchived(prev, s.url, true)); // re-renders (with the banner) + persists
}

function undoArchive() {
  if (!pendingUndo) return;
  const prev = pendingUndo.prev;
  clearUndo();
  applyServers(prev); // restore the exact prior array (star + position), re-render, persist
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
const GRIP_SVG =
  '<svg viewBox="0 0 10 16" width="10" height="16" aria-hidden="true">' +
  '<circle cx="2" cy="3" r="1.25"/><circle cx="8" cy="3" r="1.25"/>' +
  '<circle cx="2" cy="8" r="1.25"/><circle cx="8" cy="8" r="1.25"/>' +
  '<circle cx="2" cy="13" r="1.25"/><circle cx="8" cy="13" r="1.25"/></svg>';

// ---- per-row inline rename ------------------------------------------------
// renamingUrl marks the one row (if any) currently showing its rename input
// in place of the name link — checked by refreshServerNames so a background
// name sync can never blow away an edit the member is mid-typing.
let renamingUrl = null;
// closeActiveRename cancels whatever row is currently mid-edit (if any) —
// called before opening a new one, so only one row edits at a time.
let closeActiveRename = null;

// enterRenameMode swaps ONE row's own DOM (never the whole #spaces list) into
// an inline edit — critical because closeActiveRename (below) must be able to
// close a PREVIOUS row's edit without invalidating the `li` the member just
// clicked into. A full showVault() re-render here would detach that `li` out
// from under the click handler still running on it.
function enterRenameMode(li, s, sortable) {
  closeActiveRename?.();
  renamingUrl = s.url;

  li.replaceChildren();
  const star = renderRowStar(s);
  li.append(star);

  const main = document.createElement("div");
  main.className = "srv-main";
  const input = document.createElement("input");
  input.type = "text";
  input.className = "rename-field";
  input.maxLength = 60;
  input.autocomplete = "off";
  input.autocapitalize = "words";
  input.spellcheck = false;
  input.value = labelOf(s);
  input.setAttribute("aria-label", "Rename this space");
  main.append(input);
  li.append(main);

  const confirm = document.createElement("button");
  confirm.type = "button";
  confirm.className = "row-rename-confirm";
  confirm.setAttribute("aria-label", "Save name");
  confirm.innerHTML = TICK_SVG;
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "row-rename-cancel";
  cancel.setAttribute("aria-label", "Cancel rename");
  cancel.innerHTML = XMARK_SVG;
  li.append(confirm, cancel);

  const finish = (commit) => {
    renamingUrl = null;
    closeActiveRename = null;
    if (commit) commitRename(li, s, sortable, input.value);
    else renderRowNormal(li, s, sortable); // revert THIS row only
  };
  closeActiveRename = () => finish(false);
  confirm.addEventListener("click", () => finish(true));
  cancel.addEventListener("click", () => finish(false));
  input.addEventListener("keydown", (e) => {
    if (e.key === "Enter") { e.preventDefault(); finish(true); }
    else if (e.key === "Escape") { e.preventDefault(); finish(false); }
  });
  // Synchronous, in the same click gesture that opened this — no await, no
  // re-render in between — so mobile Safari still treats this as user-
  // initiated and raises the keyboard (see the WebAuthn user-activation notes
  // elsewhere in this file for why that ordering matters).
  input.focus();
  input.select();
}

// commitRename saves a manual name override (sticky — see setCustomName)
// unless the trimmed value is empty or unchanged, in which case it's a no-op
// that just restores the normal row. Updates only THIS row's DOM (see
// enterRenameMode) — renaming never changes sort/group, so nothing else on
// the list needs to move.
async function commitRename(li, s, sortable, value) {
  const trimmed = (value || "").trim();
  if (!trimmed || trimmed === labelOf(s)) { renderRowNormal(li, s, sortable); return; }
  vault.obj.servers = setCustomName(vault.obj.servers, s.url, trimmed);
  const updated = vault.obj.servers.find((x) => x.url === s.url) || { ...s, name: trimmed, custom: true };
  renderRowNormal(li, updated, sortable);
  try {
    await saveVault();
  } catch (e) {
    vaultStatus(e.message || "Couldn't save the name.", "error");
  }
}

function renderRowStar(s) {
  const star = document.createElement("button");
  star.type = "button";
  star.className = "star" + (s.starred ? " on" : "");
  star.textContent = s.starred ? "★" : "☆";
  star.setAttribute("aria-label", (s.starred ? "Unstar " : "Star ") + labelOf(s));
  // Star/reorder act on the ACTIVE list only; archived entries ride along at the
  // tail untouched (they never render a star or grip).
  star.addEventListener("click", () => {
    const { active, archived } = partitionArchived(vault.obj.servers);
    applyServers([...toggleStar(active, s.url), ...archived]);
  });
  return star;
}

// renderRowNormal (re)builds one row's standard display — star, name+url,
// rename, archive, drag handle — replacing whatever the `li` currently holds
// (used both for the first render and to revert a row out of edit mode).
function renderRowNormal(li, s, sortable) {
  li.replaceChildren();
  li.append(renderRowStar(s));

  const main = document.createElement("div");
  main.className = "srv-main";
  const name = document.createElement("a");
  name.className = "name";
  // A clean browser has no per-space local session yet. The marker asks the
  // destination to begin its encrypted restore handoff instead of bouncing
  // straight back here; restore.js reuses this tab's unlocked home session.
  name.href = spaceRestoreURL(s.url);
  name.textContent = labelOf(s);
  const url = document.createElement("span");
  url.className = "url";
  url.textContent = s.url;
  main.append(name, url);
  li.append(main);

  // Billing state, for spaces this account created (the provisioner's ledger):
  // upgraded rows carry a quiet Supporter badge; free ones offer Upgrade.
  const ledger = billingEnabled && provisioned ? provisioned[hostOf(s.url)] : null;
  if (ledger && ledger.entitlement === "paid") {
    // The tier badge with Manage right beside it — the subscription's label
    // and its controls read as one unit.
    const row = document.createElement("span");
    row.className = "badge-row";
    const badge = document.createElement("span");
    badge.className = "supporter-badge";
    badge.textContent = tierName(ledger.tier);
    const manage = document.createElement("button");
    manage.type = "button";
    manage.className = "row-manage";
    manage.textContent = "Manage";
    manage.setAttribute("aria-label", "Manage the subscription for " + labelOf(s));
    manage.addEventListener("click", () => openPortal(hostOf(s.url), manage));
    row.append(badge, manage);
    // A cancelled subscription runs out at paid_until — say so, quietly.
    if (ledger.cancel_at_period_end && ledger.paid_until) {
      const ends = document.createElement("span");
      ends.className = "sub-ends";
      ends.textContent = "ends " + new Date(ledger.paid_until * 1000)
        .toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
      row.append(ends);
    }
    main.append(row);
  }

  // The storage meter's reading (spaces this account created; 0 = not yet
  // metered), with the space's storage allowance when one is set.
  const metered = provisioned ? provisioned[hostOf(s.url)] : null;
  if (metered && metered.storage_bytes > 0) {
    const usage = document.createElement("span");
    usage.className = "srv-usage";
    usage.textContent = metered.storage_cap > 0
      ? fmtBytes(metered.storage_bytes) + " of " + fmtBytes(metered.storage_cap) + " stored"
      : fmtBytes(metered.storage_bytes) + " stored";
    main.append(usage);
  }

  // Rename: a quiet pencil that reveals on hover (like the grip/archive icon).
  // Swaps this row's own name for an inline input, in place — no screen change.
  const rename = document.createElement("button");
  rename.type = "button";
  rename.className = "row-rename";
  rename.setAttribute("aria-label", "Rename " + labelOf(s));
  rename.innerHTML = PENCIL_SVG;
  rename.addEventListener("click", () => enterRenameMode(li, s, sortable));
  li.append(rename);

  if (ledger && ledger.entitlement !== "paid") {
    const up = document.createElement("button");
    up.type = "button";
    up.className = "row-upgrade";
    up.textContent = "Upgrade";
    up.setAttribute("aria-label", "Upgrade " + labelOf(s));
    up.addEventListener("click", () => openUpgrade(s));
    li.append(up);
  }

  // Archive: a quiet box glyph that reveals on hover (like the grip). One tap
  // sets it aside (reversible via the inline Undo); no confirmation — the archive
  // is where the permanent, strongly-worded delete lives.
  const arch = document.createElement("button");
  arch.type = "button";
  arch.className = "row-archive";
  arch.setAttribute("aria-label", "Archive " + labelOf(s));
  arch.innerHTML = ARCHIVE_SVG;
  arch.addEventListener("click", () => archiveSpace(s));
  li.append(arch);

  // The drag handle: grab to reorder (pointer), or ↑/↓ when focused (keyboard) —
  // the a11y reorder fallback. Omitted while a search filter is active (you can't
  // meaningfully reorder a filtered subset).
  if (sortable) {
    const handle = document.createElement("button");
    handle.type = "button";
    handle.className = "drag-handle";
    handle.setAttribute("aria-label", "Reorder " + labelOf(s));
    handle.innerHTML = GRIP_SVG;
    handle.addEventListener("pointerdown", (e) => startDrag(e, li));
    handle.addEventListener("keydown", (e) => {
      const dir = e.key === "ArrowUp" ? -1 : e.key === "ArrowDown" ? 1 : 0;
      if (!dir) return;
      e.preventDefault();
      const { active, archived } = partitionArchived(vault.obj.servers);
      applyServers([...moveInGroup(active, s.url, dir), ...archived]);
      focusHandle(s.url); // re-render dropped focus; put it back on the moved row
    });
    li.append(handle);
  }
}

function serverRow(s, sortable) {
  const li = document.createElement("li");
  li.dataset.url = s.url;
  renderRowNormal(li, s, sortable);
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
  const { active, archived } = partitionArchived(vault.obj.servers || []);
  const next = orderServers(active, order);
  if (next.length === active.length && next.every((s, i) => s.url === active[i].url)) return;
  vault.obj.servers = [...next, ...archived];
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

async function persistVault(status = vaultStatus) {
  status("Saving…", "busy");
  try {
    await saveVault();
    status("Saved.", "ok");
  } catch (e) {
    status(e.message || "Couldn't save your changes.", "error");
  }
}

// ---- keeping saved names in sync with the space's own name ---------------------

// refreshServerNames is a best-effort background sync, fired once each time the
// vault opens: for every saved space, ask the space itself (its own GET
// /api/group — public, unauthenticated branding, same data the join cards show)
// what it's currently called, and adopt it if it's changed. Silent throughout —
// an unreachable/offline/older-build space just keeps whatever name is already
// stored; there's nothing here worth surfacing as an error.
async function refreshServerNames() {
  if (!vault) return;
  const targets = refreshableServers(vault.obj.servers);
  if (!targets.length) return;
  const names = await Promise.all(targets.map((s) => fetchGroupName(s.url)));
  let next = vault.obj.servers;
  targets.forEach((s, i) => { next = applyGroupName(next, s.url, names[i]); });
  if (next === vault.obj.servers) return;
  vault.obj.servers = next;
  // Don't yank whatever screen is showing out from under the member — only
  // re-render if the vault list is still on screen AND nobody's mid-rename
  // (fetches here can take up to 5s; a re-render mid-edit would wipe the
  // in-progress input the member is typing into).
  if (!renamingUrl && !$("vault").classList.contains("hidden")) showVault();
  try { await saveVault(); } catch { /* best-effort; the next vault open retries */ }
}

// fetchGroupName reads one space's current display name, or null on any
// failure (offline, network error, an older build with no CORS header, or a
// slow instance — capped at 5s so one dead space can't stall the others).
async function fetchGroupName(url) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), 5000);
  try {
    const res = await fetch(url.replace(/\/+$/, "") + "/api/group", { signal: ctrl.signal });
    if (!res.ok) return null;
    const body = await res.json();
    return typeof body.name === "string" ? body.name : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

// ---- upgrade a space ----------------------------------------------------------

function upgradeStatus(msg, kind) {
  const el = $("upgrade-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// tierName maps a ledger tier key to its member-facing name; spaces upgraded
// under a tier that's since left the price book still get a badge.
function tierName(key) {
  const t = billingTiers.find((x) => x.key === key);
  return (t && t.name) || "Supporter";
}

// openUpgrade shows the plan picker for one space. The payment itself is
// Stripe's hosted page; this screen only chooses the plan and hands off.
function openUpgrade(s) {
  $("vault").classList.add("hidden");
  $("upgrade").classList.remove("hidden");
  $("upgrade-host").textContent = hostOf(s.url);
  upgradeStatus("");
  const box = $("upgrade-tiers");
  box.textContent = "";
  for (const t of billingTiers) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "tier-btn";
    const name = document.createElement("span");
    name.className = "tier-name";
    name.textContent = t.name;
    const price = document.createElement("span");
    price.className = "tier-price";
    price.textContent = t.label;
    btn.append(name, price);
    btn.addEventListener("click", () => startUpgrade(hostOf(s.url), t.key, box));
    box.append(btn);
  }
}

function closeUpgrade() {
  $("upgrade").classList.add("hidden");
  showVault();
}

// startUpgrade begins the checkout round trip for the chosen plan: home mints a
// Stripe Checkout link (ownership enforced by the provisioner's ledger) and we
// follow it in the same tab — Stripe brings you back here with ?upgraded=<host>
// when it's done, and Cancel comes straight back too.
async function startUpgrade(host, tier, box) {
  for (const b of box.querySelectorAll("button")) b.disabled = true;
  upgradeStatus("Opening checkout…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host) + "/checkout", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ tier }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't start the upgrade (HTTP ${res.status}).`);
    if (!body.url) throw new Error("The checkout link didn't come back — try again.");
    location.href = body.url;
  } catch (e) {
    upgradeStatus(e.message || "Couldn't start the upgrade.", "error");
    for (const b of box.querySelectorAll("button")) b.disabled = false;
  }
}

// openPortal hands off to Stripe's Billing Portal for one space — cancel,
// change card, invoices. Same-tab round trip; the portal's Return link comes
// back here.
async function openPortal(host, btn) {
  btn.disabled = true;
  vaultStatus("Opening your billing page…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host) + "/portal", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token },
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't open the billing page (HTTP ${res.status}).`);
    if (!body.url) throw new Error("The billing link didn't come back — try again.");
    location.href = body.url;
  } catch (e) {
    vaultStatus(e.message || "Couldn't open the billing page.", "error");
    btn.disabled = false;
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
  // The proof-of-work gate, when this home server runs one: fetch a challenge
  // and grind it out right here, during the fader's build phase — the CPU
  // burn IS the "Hold on…" moment. bits 0 = no gate, nothing to solve.
  const proof = await solveCreateChallenge();
  const res = await fetch("/api/spaces", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
    body: JSON.stringify(proof || {}),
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
  vault.obj.removed = clearTombstone(vault.obj.removed, url); // a deliberate add wins
  try {
    await saveVault();
  } catch {
    // The space exists even if the vault save raced — still confirm it; the
    // entry lands on the next successful save.
  }
  return { host, setupLink: body.setup_link };
}

// solveCreateChallenge grinds the home server's hashcash challenge: find a
// nonce where SHA-256(challenge + ":" + nonce) clears the difficulty. Async
// digests yield to the event loop, so the fader's build animation keeps
// breathing while we work. null when the server runs no gate.
async function solveCreateChallenge() {
  const res = await fetch("/api/spaces/challenge", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token },
  });
  const c = await res.json().catch(() => ({}));
  if (!res.ok || !c.bits) return null;
  const enc = new TextEncoder();
  for (let n = 0; ; n++) {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(c.challenge + ":" + n)));
    if (leadingZeroBits(digest) >= c.bits) return { challenge: c.challenge, nonce: String(n) };
  }
}

// tryDemo: the no-account path (POST /api/demo/challenge → grind → POST
// /api/demo). The hashcash burn IS the wait, same trade as creation; every
// outcome lands inline in #status (never a toast) — the server's messages are
// member-facing (cooldown, demos-busy) and shown verbatim. On success we go
// straight into the fresh space's setup link, same-tab like the create flow.
async function tryDemo() {
  const btn = $("try-demo");
  btn.disabled = true;
  setStatus("Preparing your demo space — a few seconds of math keeps the bots away…", "busy");
  try {
    const res = await fetch("/api/demo/challenge", { method: "POST" });
    const c = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(c.message || "Demos aren't available right now.");
    const enc = new TextEncoder();
    let nonce = null;
    for (let n = 0; ; n++) {
      const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(c.challenge + ":" + n)));
      if (leadingZeroBits(digest) >= c.bits) { nonce = String(n); break; }
    }
    setStatus("Building your demo space…", "busy");
    const create = await fetch("/api/demo", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ challenge: c.challenge, nonce }),
    });
    const body = await create.json().catch(() => ({}));
    if (!create.ok) throw new Error(body.message || "Couldn't create a demo space right now.");
    location.href = body.setup_link;
  } catch (err) {
    setStatus(err.message, "error");
    btn.disabled = false;
  }
}
$("try-demo").addEventListener("click", tryDemo);

function leadingZeroBits(bytes) {
  let bits = 0;
  for (const b of bytes) {
    if (b === 0) { bits += 8; continue; }
    for (let mask = 128; mask; mask >>= 1) {
      if (b & mask) return bits;
      bits++;
    }
  }
  return bits;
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
  clearUndo();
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

// ---- archive: list, unarchive, permanent delete --------------------------------

// archiving is the entry currently in the stern delete step of the archive.
let archiving = null;
// The last-admin guard: before letting someone drop the only saved copy of a
// space's ONLY admin key, ask the space itself (checkSoleAdmin). While
// sternSoleAdmin is set, "Delete your access" stays off; sternDestroyable
// (provisioner ownership confirmed) picks which way the note points instead.
let sternSoleAdmin = false;
let sternDestroyable = false;
// sternShell: the provisioner's ledger says this owned space was never set up
// and holds only its pre-seeded admin — an unusable shell nobody can enter.
// Deleting access to one strands a quota slot forever, so destroy is promoted
// to the only action. Server truth (the meter sweep records claimed-ness), so
// it works exactly where checkSoleAdmin can't: entries with no credentials.
let sternShell = false;

// openArchive shows the archive screen (the archived-spaces list).
function openArchive() {
  clearUndo();
  archiving = null;
  $("vault").classList.add("hidden");
  $("archive-stern").classList.add("hidden");
  $("archive-checking").classList.add("hidden");
  $("archive-main").classList.remove("hidden");
  $("archive").classList.remove("hidden");
  archiveStatus("");
  renderArchiveList();
}

function closeArchive() {
  archiving = null;
  $("archive").classList.add("hidden");
  showVault();
}

// closeArchiveStern steps back from the delete step to the archive list.
function closeArchiveStern() {
  archiving = null;
  $("archive-stern").classList.add("hidden");
  $("archive-checking").classList.add("hidden");
  $("archive-main").classList.remove("hidden");
  archiveStatus("");
}

function renderArchiveList() {
  const box = $("archive-list");
  box.textContent = "";
  const { archived } = partitionArchived(vault.obj.servers || []);
  if (!archived.length) {
    box.append(emptyLine("Nothing archived."));
    return;
  }
  const ul = document.createElement("ul");
  ul.className = "servers archived";
  for (const s of archived) ul.append(archiveRow(s));
  box.append(ul);
}

function archiveRow(s) {
  const li = document.createElement("li");
  li.dataset.url = s.url;

  const main = document.createElement("div");
  main.className = "srv-main";
  const name = document.createElement("span"); // plain text — archived spaces stay quiet
  name.className = "name";
  name.textContent = labelOf(s);
  const url = document.createElement("span");
  url.className = "url";
  url.textContent = s.url;
  main.append(name, url);

  const unarch = document.createElement("button");
  unarch.type = "button";
  unarch.className = "pill";
  unarch.textContent = "Unarchive";
  unarch.addEventListener("click", () => unarchiveSpace(s));

  const del = document.createElement("button");
  del.type = "button";
  del.className = "pill danger-ink";
  del.textContent = "Delete…";
  del.addEventListener("click", () => openArchiveDelete(s));

  li.append(main, unarch, del);
  return li;
}

// unarchiveSpace moves the entry back to the active list.
function unarchiveSpace(s) {
  vault.obj.servers = setArchived(vault.obj.servers, s.url, false);
  if (!partitionArchived(vault.obj.servers).archived.length) {
    closeArchive();  // archive is empty now — the space is back on the list
    persistVault();
    return;
  }
  renderArchiveList();
  persistVault(archiveStatus);
}

// The stern step assembles BEFORE it shows: both checks (ownership → destroy
// zone, last-admin → hold) run first, so pieces never pop into a visible panel.
// A fast answer shows no loader at all; past STERN_LOADER_DELAY_MS the spinner
// appears, and at STERN_CHECK_CAP_MS we reveal with whatever has settled — a
// straggler still applies live (rare, and correctness beats stillness).
const STERN_LOADER_DELAY_MS = 150;
const STERN_CHECK_CAP_MS = 2500;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// openArchiveDelete opens the stern permanent-delete step for one archived space.
// "Delete your access" (drop the saved entry) is offered unless the space reports
// this is its ONLY admin key (checkSoleAdmin); for a space THIS account created,
// the deeper "destroy for everyone" is revealed too (ownership checked against
// the provisioner ledger; the server re-enforces it on delete).
async function openArchiveDelete(s) {
  archiving = s;
  sternSoleAdmin = false;
  sternDestroyable = false;
  sternShell = false;
  const host = hostOf(s.url);
  $("stern-name").textContent = labelOf(s);
  $("stern-host").textContent = host;
  $("delete-arm").value = "";
  $("delete-arm").placeholder = host;
  $("delete-access").disabled = true;
  $("sole-admin-note").classList.add("hidden");
  $("destroy-zone").classList.add("hidden");
  $("destroy-forever").disabled = true;
  $("archive-main").classList.add("hidden");
  $("archive-stern").classList.add("hidden");
  $("archive-checking").classList.add("hidden");
  archiveStatus("");

  const checks = Promise.allSettled([checkOwnership(s, host), checkSoleAdmin(s)]);
  const fast = await Promise.race([checks.then(() => true), sleep(STERN_LOADER_DELAY_MS).then(() => false)]);
  if (archiving !== s) return; // backed out mid-check
  if (!fast) {
    $("archive-checking").classList.remove("hidden");
    await Promise.race([checks, sleep(STERN_CHECK_CAP_MS)]);
    if (archiving !== s) return;
    $("archive-checking").classList.add("hidden");
  }
  updateSternHold();
  $("archive-stern").classList.remove("hidden");
}

// checkOwnership learns whether THIS account created the space (the provisioner
// ledger), which puts "destroy for everyone" on the table. Rendering happens in
// updateSternHold — this only sets the flag, so it composes with the pre-reveal
// assembly above and still applies live if it straggles past the cap.
function checkOwnership(s, host) {
  if (!spacesEnabled) return Promise.resolve();
  return apiJSON("/api/spaces", { headers: { Authorization: "Bearer " + state.token } })
    .then((r) => {
      const row = (r.spaces || []).find((sp) => sp.host === host);
      if (row && archiving === s) {
        sternDestroyable = true;
        // An owned space the ledger has SEEN (a sweep ran) but that was never
        // set up and never joined is an unusable shell — and when the entry
        // carries no credentials (never enrolled), no live check could ever
        // say otherwise. Promote destroy; deleting access would only strand
        // the quota slot.
        const token = s.credentials && s.credentials.token;
        sternShell = !token && !row.setup_complete && (row.members || 1) <= 1 && !!row.metered_at;
        prefetchLogin(); // the destroy ceremony needs fresh options (Safari gesture rule)
        updateSternHold();
      }
    })
    .catch(() => { /* can't confirm ownership — don't offer the destroy */ });
}

// checkSoleAdmin asks the space itself — with the saved session token, straight
// from the browser so this server stays blind to which spaces the user holds —
// whether this key is its ONLY admin key (instances answer CORS for exactly this
// origin on /api/me). Fails OPEN: an unreachable space or an older build without
// the field must never make its entry undeletable, so the hold only ever engages
// on a positive answer.
function checkSoleAdmin(s) {
  const token = s.credentials && s.credentials.token;
  if (!token) return Promise.resolve();
  let url;
  try { url = new URL("/api/me?token=" + encodeURIComponent(token), s.url); } catch { return Promise.resolve(); }
  return fetch(url, { signal: AbortSignal.timeout(8000) })
    .then((r) => (r.ok ? r.json() : null))
    .then((me) => {
      if (soleAdminHold(me) && archiving === s) {
        sternSoleAdmin = true;
        updateSternHold();
      }
    })
    .catch(() => { /* no answer — no hold */ });
}

// updateSternHold renders what the checks learned: the destroy zone when this
// account owns the space, and the last-admin hold — "Delete your access" goes
// (and stays) off. When BOTH hold (last admin of a space this account created),
// destroying is the only real action left, so it isn't offered as a footnote
// link under a dead button: the whole step flips to the destroy framing —
// title, copy, and the destroy button promoted to the primary slot. Rendering
// is declarative from the two flags, so straggling checks re-render cleanly.
function updateSternHold() {
  const destroyOnly = (sternSoleAdmin || sternShell) && sternDestroyable;
  $("stern-title").textContent = destroyOnly ? "Destroy this space?" : "Delete your access?";
  $("stern-intro").classList.toggle("hidden", destroyOnly);
  $("delete-access").classList.toggle("hidden", destroyOnly);
  $("destroy-zone").classList.toggle("hidden", !sternDestroyable);
  $("destroy-zone").classList.toggle("primary", destroyOnly);
  $("destroy-note").classList.toggle("hidden", destroyOnly);
  const destroy = $("destroy-forever");
  destroy.className = destroyOnly ? "btn-danger" : "linkish danger-link";
  destroy.textContent = destroyOnly ? "Destroy the space for everyone" : "Destroy the space for everyone…";
  const note = $("sole-admin-note");
  if (!sternSoleAdmin && !sternShell) { note.classList.add("hidden"); return; }
  if (sternShell) {
    const host = Object.assign(document.createElement("b"), { textContent: $("stern-host").textContent });
    const noUndo = Object.assign(document.createElement("b"), { textContent: "This cannot be undone." });
    note.replaceChildren(
      host, " was never set up — it has no members and no way in, but it still ",
      "counts toward your space limit. Destroying it frees that slot. ", noUndo,
    );
  } else if (destroyOnly) {
    const host = Object.assign(document.createElement("b"), { textContent: $("stern-host").textContent });
    const noUndo = Object.assign(document.createElement("b"), { textContent: "This cannot be undone." });
    note.replaceChildren(
      "This is the only admin key for ", host, " — deleting just your access would ",
      "leave the space running with no admin, forever, and still counting toward ",
      "your space limit. You created it, so you can destroy the space for everyone ",
      "instead, which frees that slot: every message, photo, and member in it. ", noUndo,
    );
  } else {
    note.textContent =
      "This is the space's only admin key. Deleting it would leave the space " +
      "running with no admin, forever. Make another member an admin first, then " +
      "come back to delete your access.";
  }
  note.classList.remove("hidden");
  $("delete-access").disabled = true;
}

// After a delete/destroy empties the entry, return to wherever makes sense: the
// archive list if anything's left, else the main list.
function afterDelete(okMsg) {
  archiving = null;
  if (partitionArchived(vault.obj.servers).archived.length) {
    closeArchiveStern();
    renderArchiveList();
    archiveStatus(okMsg, "ok");
  } else {
    closeArchive();
    vaultStatus(okMsg, "ok");
  }
}

// deleteAccess drops the saved entry from the vault — permanently. The space
// keeps running for everyone else; this only removes THIS account's saved way
// back in (the strongly-worded warning makes that consequence explicit).
async function deleteAccess() {
  if (!archiving || sternSoleAdmin) return; // the last-admin hold — see updateSternHold
  const s = archiving;
  vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== s.url);
  // The tombstone makes the removal STICK: signed-in devices drop their copy
  // and stop re-pushing it, instead of resurrecting the entry on next sync.
  vault.obj.removed = addTombstone(vault.obj.removed, s.url, Date.now());
  archiveStatus("Deleting…", "busy");
  try {
    await saveVault();
    afterDelete("Removed from your account.");
  } catch (e) {
    archiveStatus(e.message || "Couldn't save the change.", "error");
  }
}

// destroyForEveryone is the owner-only deeper action: a FRESH passkey ceremony
// (a link token alone can never destroy a space) then DELETE against the
// provisioner, which re-checks ownership against its ledger.
async function destroyForEveryone() {
  if (!archiving) return;
  const s = archiving;
  const host = $("stern-host").textContent;
  const btn = $("destroy-forever");
  btn.disabled = true;
  archiveStatus("Confirm it’s you…", "busy");
  let proof;
  try {
    ({ proof } = await runLogin(loginBegin));
  } catch (e) {
    prefetchLogin();
    archiveStatus(friendlyCeremonyError(e, "signin").message, "error");
    btn.disabled = false;
    return;
  }
  archiveStatus("Destroying the space…", "busy");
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
    vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== s.url);
    vault.obj.removed = addTombstone(vault.obj.removed, s.url, Date.now());
    try { await saveVault(); } catch { /* the space is gone; the entry retries next save */ }
    afterDelete("Space destroyed.");
  } catch (e) {
    archiveStatus(e.message || String(e), "error");
    btn.disabled = false;
  }
}

// ---- wiring -------------------------------------------------------------------

const onSignInError = (err) => {
  // A friendly, specific line for what went wrong (ceremony-errors.js), with
  // the technical crumb parenthesised. A cancelled prompt and a missing
  // credential both surface as NotAllowedError, deliberately — so that case
  // also reveals the #newhere explainer, which serves both readings: it steers
  // returning users back to Sign in and the genuinely new at Create (already
  // visible above it).
  setStatus(formatCeremonyError(err, "signin"), "error");
  if (err && err.name === "NotAllowedError") {
    $("newhere").classList.remove("hidden");
    prefetchRegister(); // ready the create ceremony in case they're new
  }
  setSignedOutBusy(false);
  prefetchLogin(); // options were spent — refresh for a retry
};

const onCreatePasskeyError = (err) => {
  setStatus(formatCeremonyError(err, "create"), "error");
  setSignedOutBusy(false);
};

if (!window.PublicKeyCredential) {
  setStatus("This browser can't sign you in — try another browser.", "error");
  setSignedOutBusy(true);
} else {
  // Both up-front buttons get pre-fetched ceremony options, so either click
  // reaches navigator.credentials.* inside the gesture (Safari activation).
  prefetchLogin();
  prefetchRegister();
  $("signin").addEventListener("click", () => signIn().catch(onSignInError));
  $("create-passkey").addEventListener("click", () => createPasskey().catch(onCreatePasskeyError));
}
$("signout").addEventListener("click", signOut);
$("open-create").addEventListener("click", openCreate);
$("create-back").addEventListener("click", closeCreate);
$("create-done").addEventListener("click", closeCreate);
// (Creating a space is the fader now — mounted in openCreate; see fader.js.)
$("archive-back").addEventListener("click", closeArchive);
$("upgrade-back").addEventListener("click", closeUpgrade);
$("archive-cancel").addEventListener("click", closeArchiveStern);
$("delete-access").addEventListener("click", deleteAccess);
$("destroy-forever").addEventListener("click", destroyForEveryone);
// The typed address arms both delete actions — exact match only. The last-admin
// hold outranks arming for "Delete your access" (destroy is the sanctioned path,
// so it still arms).
$("delete-arm").addEventListener("input", () => {
  const armed = $("delete-arm").value.trim() === $("stern-host").textContent;
  $("delete-access").disabled = !armed || sternSoleAdmin;
  $("destroy-forever").disabled = !armed;
});
// Live fuzzy filter: re-render the (unlocked) list on each keystroke. The input
// lives outside #spaces, so re-rendering the lists never steals its focus.
$("space-search").addEventListener("input", () => { if (vault) showVault(); });

// Learn whether this home server offers self-serve space creation, and reveal
// the + on the list if it does (and we're already signed in — session rehydrate).
apiJSON("/api/features")
  .then((f) => {
    spacesEnabled = !!f.spaces;
    // The no-account demo path (shown signed-out, where it matters).
    $("demo-offer").classList.toggle("hidden", !f.demo);
    if (vault) $("open-create").classList.toggle("hidden", !canCreateSpace());
    // If the list rendered before this answer, re-render: the lazy ledger read
    // (Upgrade affordance) only triggers once spacesEnabled is known.
    if (vault && !$("vault").classList.contains("hidden")) showVault();
  })
  .catch(() => { /* older home server without the endpoint: leave the + hidden */ });

// The ambient smoke + motes background (bootscene.js) drifts behind every state
// of the page, for everyone — started once, left running.
startHomeLoader();

// Rehydrate a same-tab session (e.g. a reload): the DEK and token are still in
// sessionStorage, so the vault can reopen without a ceremony. The loading chrome
// (the Eleven lockup + tagline, already up pre-paint via html.booting) hides the
// Sign-in flash until the list has decrypted; finishHomeLoader lifts it — fading
// the content in over the smoke — whether we land on the vault or, if the session
// went stale, back on Sign-in.
if (state.token && state.dek) {
  (async () => {
    try {
      const got = await fetchBlob(state.token);
      if (got) {
        dekKey = await importDEK(state.dek);
        const opened = await openBlob(got.bytes, dekKey);
        vault = { obj: opened.obj, keys: opened.keys, version: got.version };
        setStatus("");
        showVault();
        refreshServerNames();
      }
    } catch { /* token or DEK went stale; the button still works */ }
    finally { finishHomeLoader(); }
  })();
}
