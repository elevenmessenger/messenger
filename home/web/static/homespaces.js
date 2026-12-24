// 🤖 homespaces.js: the signed-in spaces list, split out of home.js
// (docs/home-modules.md, slice 3): the list itself (search, Starred/More, the
// empty states), each space's row (star, name, billing badge, storage, archive,
// drag handle), the inline archive Undo, the Archived (N) entry point that
// lazy-loads homearchive.js, and drag/keyboard reordering. home.js's
// showVault() owns the screen around it (other screens, deep links, claims)
// and calls renderSpaceList().
//
// Shared state comes from homestate.js; the home.js behaviours it calls back
// into (billing, sign-in, status lines) come through homeverbs.js.
import {
  partitionServers, partitionArchived, setArchived, spaceRestoreURL,
  toggleStar, moveInGroup, orderServers, filterServers, spaceDetails,
  spaceHost as hostOf, spaceLabel as labelOf, pendingSetup,
} from "/static/serverlist.js";
import { rejoinDue } from "/static/lockedout.js";
import { namelessSpaces } from "/static/spacenames.js";
import { vault, provisioned, billingEnabled } from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";

const $ = (id) => document.getElementById(id);

// renderSpaceList draws the signed-in list into #spaces.
// 🤖 It's drawn again whenever something arrives (home's features, the billing
// ledger, a name), so whoever was on a button in it stays on that button.
export function renderSpaceList() {
  const box = $("spaces");
  const on = document.activeElement;
  const held = on && box.contains(on) && on.classList[0];
  const url = held && on.closest("li")?.dataset.url;
  drawSpaceList(box);
  if (held) (url ? rowOf(url) : box)?.querySelector("." + held)?.focus({ preventScroll: true });
}

function drawSpaceList(box) {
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

  // The invite-only card belongs only to the truly-empty state — someone
  // with archived spaces already has Eleven.
  // 🤖 Someone who started fresh has spaces to rejoin: that card says so
  // instead (homelockedout.js paintRejoin).
  const rejoin = rejoinDue(vault.obj);
  $("fresh-rejoin").classList.add("hidden");
  $("fresh-done").classList.add("hidden");
  $("invite-note").classList.toggle("hidden", rejoin || !!(active.length || archived.length));
  if (rejoin) {
    import("/static/homelockedout.js").then((m) => { if (vault && rejoinDue(vault.obj)) m.paintRejoin(); }).catch(() => { /* offline: just the empty list */ });
  } else if (!active.length) {
    box.append(emptyLine(archived.length
      ? "All your spaces are archived — open the archive to bring one back."
      : "None (yet). Creating is invite-only for now."));
    // Truly empty + signed in through an anchor: this may be the wrong-door
    // landing — their spaces could live under an older passkey account.
    const m = sessionMethod();
    if (!archived.length && m && m !== "passkey" && window.PublicKeyCredential)
      box.append(bringOverLine());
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

  // 🤖 A space saved before it was named: ask it what it's called now.
  if (namelessSpaces(vault.obj.servers).length)
    import("/static/homespacenames.js").then((m) => m.lookUpNames()).catch(() => { /* offline: another time */ });
}

// 🤖 showNames redraws the list with names that just arrived. Never under a row
// that's being dragged.
let namesWaiting = false;
export function showNames() {
  if (!vault || $("vault").classList.contains("hidden")) return;
  if (drag) { namesWaiting = true; return; }
  renderSpaceList();
}

// ---- archive: undo banner + entry point --------------------------------------
// pendingUndo holds the pre-archive servers snapshot so a single tap fully
// restores the entry (its star + exact position), not just the archived flag.
let pendingUndo = null; // { name, prev } | null
let undoTimer = 0;

export function clearUndo() {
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
  undoTimer = setTimeout(() => { pendingUndo = null; if (vault) verbs.showVault(); }, 8000);
  applyServers(setArchived(prev, s.url, true)); // re-renders (with the banner) + persists
}

function undoArchive() {
  if (!pendingUndo) return;
  const prev = pendingUndo.prev;
  clearUndo();
  applyServers(prev); // restore the exact prior array (star + position), re-render, persist
}

export function emptyLine(text) {
  const p = document.createElement("p");
  p.className = "empty";
  p.textContent = text;
  return p;
}

// Which method is holding THIS session up — the persisted session records it;
// the last-signin marker covers a tab-only (unpersisted) session. "" when
// unknowable.
function sessionMethod() {
  const s = verbs.persistedSession();
  if (s && s.method) return s.method;
  try { return localStorage.getItem("home_last_signin") || ""; } catch { return ""; }
}

// The wrong-door landing: an Apple/email sign-in that resolves a brand-new
// account shows an empty list — but this person's spaces may live under the
// passkey they used before anchors existed. Offer the bridge in place: the
// ordinary passkey door, run from the signed-in view. verbs.signIn() touches no
// state until the ceremony succeeds, so cancelling leaves this session
// exactly as it was; success swaps to the passkey account, where Sign-in
// options → Add pulls this anchor over (the combine flow).
function bringOverLine() {
  const p = document.createElement("p");
  p.className = "empty";
  const b = document.createElement("button");
  b.type = "button";
  b.className = "passkey-link";
  b.textContent = "Sign in with your passkey";
  b.addEventListener("click", () => {
    b.disabled = true;
    verbs.vaultStatus("Confirming it’s you…", "busy");
    verbs.signIn().then(() => verbs.vaultStatus(""), () => {
      verbs.vaultStatus("That passkey didn’t confirm — nothing has changed.", "error");
    }).finally(() => { b.disabled = false; verbs.setSignedOutBusy(false); verbs.setStatus(""); });
  });
  p.append("Already have spaces? ", b, " to bring them over.");
  return p;
}

function sectionHeading(text) {
  const h = document.createElement("div");
  h.className = "spaces-head";
  h.textContent = text;
  return h;
}

// twinDetail is the address of a saved space whose label collides with another
// entry's (active or archived), else "" — the only on-screen use of a space's
// address in the list.
export function twinDetail(s) {
  return spaceDetails((vault && vault.obj.servers) || []).get(s.url) || "";
}
// a11yLabelOf is labelOf plus the twin's address, so a screen reader's
// "Archive Unnamed space" buttons stay distinguishable too.
function a11yLabelOf(s) {
  const twin = twinDetail(s);
  return twin ? labelOf(s) + " (" + twin + ")" : labelOf(s);
}
export function detailLine(text) {
  const d = document.createElement("span");
  d.className = "srv-detail";
  d.textContent = text;
  return d;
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

function serverRow(s, sortable) {
  const li = document.createElement("li");
  li.dataset.url = s.url;

  const star = document.createElement("button");
  star.type = "button";
  star.className = "star" + (s.starred ? " on" : "");
  star.textContent = s.starred ? "★" : "☆";
  star.setAttribute("aria-label", (s.starred ? "Unstar " : "Star ") + a11yLabelOf(s));
  // Star/reorder act on the ACTIVE list only; archived entries ride along at the
  // tail untouched (they never render a star or grip).
  star.addEventListener("click", () => {
    const { active, archived } = partitionArchived(vault.obj.servers);
    applyServers([...toggleStar(active, s.url), ...archived]);
  });

  const main = document.createElement("div");
  main.className = "srv-main";
  const name = document.createElement("a");
  name.className = "name";
  // A clean browser has no per-space local session yet. The marker asks the
  // destination to begin its encrypted restore handoff instead of bouncing
  // straight back here; restore.js reuses this tab's unlocked home session.
  name.href = spaceRestoreURL(s.url);
  name.textContent = labelOf(s);
  // 🤖 Created here but not set up yet: the row finishes setting it up.
  const setup = pendingSetup(s);
  if (setup) name.href = setup;
  // Spaces go by name here — the address stays off the row. 🤖 It survives
  // only on TWINS (two "Family"s, several unnamed), as a quiet visible line
  // (not a tooltip: touch and screen readers need it too) — the one thing
  // that tells them apart (serverlist.js spaceDetails).
  main.append(name);
  if (setup) main.append(detailLine("Not set up yet. Open it to finish."));
  const twin = twinDetail(s);
  if (twin) main.append(detailLine(twin));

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
    badge.textContent = verbs.tierName(ledger.tier);
    const manage = document.createElement("button");
    manage.type = "button";
    manage.className = "row-manage";
    manage.textContent = "Manage";
    manage.setAttribute("aria-label", "Manage the subscription for " + a11yLabelOf(s));
    manage.addEventListener("click", () => verbs.openPortal(hostOf(s.url), manage));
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
      ? verbs.fmtBytes(metered.storage_bytes) + " of " + verbs.fmtBytes(metered.storage_cap) + " stored"
      : verbs.fmtBytes(metered.storage_bytes) + " stored";
    main.append(usage);
  }

  li.append(star, main);

  if (ledger && ledger.entitlement !== "paid") {
    const up = document.createElement("button");
    up.type = "button";
    up.className = "row-upgrade";
    up.textContent = "Upgrade";
    up.setAttribute("aria-label", "Upgrade " + a11yLabelOf(s));
    up.addEventListener("click", () => verbs.openUpgrade(s));
    li.append(up);
  }

  // Archive: a quiet box glyph that reveals on hover (like the grip). One tap
  // sets it aside (reversible via the inline Undo); no confirmation — the archive
  // is where the permanent, strongly-worded delete lives.
  const arch = document.createElement("button");
  arch.type = "button";
  arch.className = "row-archive";
  arch.setAttribute("aria-label", "Archive " + a11yLabelOf(s));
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
    handle.setAttribute("aria-label", "Reorder " + a11yLabelOf(s));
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

  return li;
}

function rowOf(url) {
  return [...$("spaces").querySelectorAll("li")].find((li) => li.dataset.url === url);
}
function focusHandle(url) { rowOf(url)?.querySelector(".drag-handle")?.focus(); }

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
  if (namesWaiting) { namesWaiting = false; showNames(); }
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
  verbs.showVault();
  persistVault();
}

export async function persistVault(status = verbs.vaultStatus) {
  status("Saving…", "busy");
  try {
    await verbs.saveVault();
    status("Saved.", "ok");
  } catch (e) {
    status(e.message || "Couldn't save your changes.", "error");
  }
}

// ---- archive: list, unarchive, permanent delete --------------------------------
// 🤖 The archive screen is homearchive.js, loaded the first time it opens (most
// visits never do; docs/home-modules.md § Performance). archiveScreen is the
// loaded module, so sign-out can reset it.
export let archiveScreen = null;
export function openArchive() {
  import("/static/homearchive.js").then((m) => {
    archiveScreen = m;
    m.openArchive();
  }, () => verbs.vaultStatus("Couldn't open the archive. Check your connection and try again.", "error"));
}
