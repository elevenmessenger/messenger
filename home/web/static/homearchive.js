// 🤖 homearchive.js: the archive screen (archived spaces, unarchive, and the
// stern permanent-delete step), split out of home.js (docs/home-modules.md,
// slice 2). Most visits never open the archive, so home.js loads this module
// with import() the first time the screen opens rather than at boot.
//
// Shared state comes from homestate.js (live bindings); the few home.js
// behaviours it needs come through the verbs registry (homeverbs.js), which
// home.js fills at boot, so there is no import cycle. The archive's entry
// point and the "Archived · Undo" banner stay with the spaces list, which
// draws them on every render.
import {
  partitionArchived, setArchived, soleAdminHold, addTombstone, deleteArmPhrase, deleteArmMatches,
  spaceHost as hostOf, spaceLabel as labelOf,
} from "/static/serverlist.js";
import { apiJSON, runLogin } from "/static/backup-core.js";
import { friendlyCeremonyError } from "/static/ceremony-errors.js";
import { state, vault, spacesEnabled, loginBegin } from "/static/homestate.js";
import { passkeyUsed } from "/static/homepasskeyentry.js";
import { verbs } from "/static/homeverbs.js";

const $ = (id) => document.getElementById(id);

function archiveStatus(msg, kind) {
  const el = $("archive-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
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
// Deleting access to one strands a running, unreachable space, so destroy is promoted
// to the only action. Server truth (the meter sweep records claimed-ness), so
// it works exactly where checkSoleAdmin can't: entries with no credentials.
let sternShell = false;
// sternPaid: the ledger says this space has a live subscription — destroying
// it also cancels that subscription (the provisioner enforces it), and the
// ceremony copy must say so.
let sternPaid = false;
// 🤖 sternHost: the open space's address — the provisioner's key for a destroy,
// held here rather than read back off the page (it's no longer shown).
// sternArm: what the person types to arm the delete (its name, or "delete").
let sternHost = "";
let sternArm = "delete";

// openArchive shows the archive screen (the archived-spaces list).
export function openArchive() {
  verbs.clearUndo();
  archiving = null;
  verbs.hideVault();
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
  verbs.showVault();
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
    box.append(verbs.emptyLine("Nothing archived."));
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
  main.append(name);
  const twin = verbs.twinDetail(s); // the address only to tell twins apart (see serverRow)
  if (twin) main.append(verbs.detailLine(twin));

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
    verbs.persistVault();
    return;
  }
  renderArchiveList();
  verbs.persistVault(archiveStatus);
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
  sternPaid = false;
  const host = hostOf(s.url);
  sternHost = host; // the provisioner's key for destroy — never shown
  sternArm = deleteArmPhrase(s);
  $("stern-name").textContent = labelOf(s);
  // A twin's address beside its name, so it's clear WHICH "Unnamed space" goes.
  const twin = verbs.twinDetail(s);
  $("stern-detail").textContent = twin ? " (" + twin + ")" : "";
  $("stern-detail").classList.toggle("hidden", !twin);
  $("delete-arm").value = "";
  $("delete-arm").placeholder = sternArm;
  $("delete-arm").setAttribute("aria-label", sternArm === "delete"
    ? "Type delete to confirm" : "Type the space's name to confirm");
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
        sternPaid = row.entitlement === "paid";
        // An owned space the ledger has SEEN (a sweep ran) but that was never
        // set up and never joined is an unusable shell — and when the entry
        // carries no credentials (never enrolled), no live check could ever
        // say otherwise. Promote destroy; deleting access would only strand
        // a running space nobody can reach.
        const token = s.credentials && s.credentials.token;
        sternShell = !token && !row.setup_complete && (row.members || 1) <= 1 && !!row.metered_at;
        verbs.prefetchLogin(); // the destroy ceremony needs fresh options (Safari gesture rule)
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
  $("destroy-paid").classList.toggle("hidden", !sternPaid);
  const note = $("sole-admin-note");
  // The subscription line rides every destroy framing for a paid space — the
  // one thing a payer needs to hear before the button.
  const paidLine = sternPaid ? ["Its subscription is cancelled with it — no further charges. "] : [];
  if (!sternSoleAdmin && !sternShell) { note.classList.add("hidden"); return; }
  if (sternShell) {
    const host = Object.assign(document.createElement("b"), { textContent: labelOf(archiving) });
    const noUndo = Object.assign(document.createElement("b"), { textContent: "This cannot be undone." });
    note.replaceChildren(
      host, " was never set up — it has no members and no way in, but it's still ",
      "running. Destroying it removes it. ", ...paidLine, noUndo,
    );
  } else if (destroyOnly) {
    const host = Object.assign(document.createElement("b"), { textContent: labelOf(archiving) });
    const noUndo = Object.assign(document.createElement("b"), { textContent: "This cannot be undone." });
    note.replaceChildren(
      "This is the only admin key for ", host, " — deleting just your access would ",
      "leave the space running with no admin, forever. You created it, so you can ",
      "destroy the space for everyone instead: every message, photo, and member in it. ",
      ...paidLine, noUndo,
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
    verbs.vaultStatus(okMsg, "ok");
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
    await verbs.saveVault();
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
  const host = sternHost;
  const btn = $("destroy-forever");
  btn.disabled = true;
  archiveStatus("Confirm it’s you…", "busy");
  let proof;
  try {
    const used = await runLogin(loginBegin);
    proof = used.proof;
    verbs.noteProof(proof); // fills the confirm-step pocket (Sign-in options)
    passkeyUsed(used); // 🤖 homepasskeyentry.js: its own way in, if it has none
  } catch (e) {
    verbs.prefetchLogin();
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
    try { await verbs.saveVault(); } catch { /* the space is gone; the entry retries next save */ }
    afterDelete("Space destroyed.");
  } catch (e) {
    archiveStatus(e.message || String(e), "error");
    btn.disabled = false;
  }
}

// reset is sign-out's hook: forget the space the delete step was open for.
export function reset() {
  archiving = null;
}

// ---- wiring (runs once, on first open) -----------------------------------------
$("archive-back").addEventListener("click", closeArchive);
$("archive-cancel").addEventListener("click", closeArchiveStern);
$("delete-access").addEventListener("click", deleteAccess);
$("destroy-forever").addEventListener("click", destroyForEveryone);
// The typed name (or "delete", for a space without a typeable one) arms both
// delete actions — matched forgivingly (serverlist.js deleteArmMatches). The
// last-admin hold outranks arming for "Delete your access" (destroy is the
// sanctioned path, so it still arms).
$("delete-arm").addEventListener("input", () => {
  const armed = deleteArmMatches($("delete-arm").value, sternArm);
  $("delete-access").disabled = !armed || sternSoleAdmin;
  $("destroy-forever").disabled = !armed;
});
