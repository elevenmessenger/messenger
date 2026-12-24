// 🤖 homemethods.js: Sign-in options on the home page, split out of home.js
// (docs/home-modules.md, slice 7). Sign-in options (#1098) is the account's
// list of ways to sign in: the proof pocket that gates changes, the intents
// a confirm step resumes, the list itself with its row menus, renaming and
// removal (method labels), and the confirm step that proves it's you before
// a change. Adding a method lives in homeaddmethod.js; combining two
// accounts in homecombine.js. Both import from here; this module reaches
// them (and home.js) through homeverbs.js, so there's no import cycle.
//
// Eager: home.js's boot and sign-in paths use the proof pocket.
import { unpackBlob } from "/static/crypto.js";
import { strandsVault } from "/static/devicekey.js";
import { apiJSON, fetchBlob, runLogin } from "/static/backup-core.js";
import { friendlyCeremonyError } from "/static/ceremony-errors.js";
import {
  anchors, dekKey, DOORS, livePasskeys, loginBegin, METHOD_SCREENS, pendingIntent, setAnchors,
  setCombine, setLivePasskeys, setPasskeyAddBegin, setPendingIntent, state, vault,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { openDevices } from "/static/homedevices.js";
import { passkeyUsed } from "/static/homepasskeyentry.js";
import {
  accountHasPhrase, canMakePhrase, doRemovePhrase, fixButton, focusPhraseRow, onlySignsIn, openConfirmPhrase,
  openPhraseMake, renderPhraseGroup, setArmedPhraseRemove, setPhraseMakeFrom, signsOnlyBadge,
} from "/static/homephrase.js";
import { emptyLine } from "/static/homespaces.js";

const $ = (id) => document.getElementById(id);

// ---- sign-in options (issue #1098) ----------------------------------------------

// The ceremony-proof pocket. Removing or adding a sign-in method needs a
// FRESH proof (the server holds them to a 5-minute window — stateless.go's
// ceremonyWindow); every ceremony that mints one drops it here, and
// freshProof answers only while a client-side mirror of that window still
// has margin, so a call never leaves with a proof that will be refused on
// arrival. The pocket mirrors into sessionStorage — same tab, like the
// round-trip markers — because adding Apple or an OIDC provider IS a
// full-page navigation: without the mirror, every return leg came back to
// an empty pocket and the next change re-demanded a ceremony inside the
// same 5-minute window. Sign-out drops it (proofs are per-person).
export const PROOF_TTL_MS = 5 * 60 * 1000;
export const PROOF_MARGIN_MS = 10 * 1000;
export let ceremonyProof = null; // { proof, expires } | null
export function noteProof(proof, expires) {
  if (!proof) return;
  ceremonyProof = { proof, expires: expires || Date.now() + PROOF_TTL_MS };
  try { sessionStorage.setItem("home_proof", JSON.stringify(ceremonyProof)); } catch { /* memory still holds it */ }
}
export function dropProof() {
  ceremonyProof = null;
  try { sessionStorage.removeItem("home_proof"); } catch { /* nothing stored */ }
}
// 🤖 freshProofFor: the proof only when it has at least `ms` left — the
// phrase card checks before it opens, so making a phrase never outlives it.
export function freshProofFor(ms) {
  const p = freshProof();
  return p && ceremonyProof.expires - ms > Date.now() ? p : null;
}
export function freshProof() {
  if (!ceremonyProof) {
    try { ceremonyProof = JSON.parse(sessionStorage.getItem("home_proof") || "null"); } catch { /* mangled — an empty pocket */ }
  }
  return ceremonyProof && ceremonyProof.expires - PROOF_MARGIN_MS > Date.now()
    ? ceremonyProof.proof : null;
}

// The kind vocabulary, generalized: every sign-in method the product knows,
// in listing order. A linked kind's ADD lives in each of its rows' kebab (a
// plain "Add another" — the row already names the kind); a kind with ZERO
// linked entries gets a big first-add button below the list instead. Future
// doors (google/microsoft) slot in here — same shape, gated by their DOORS
// flag — with no restructuring.
const METHOD_KINDS = [
  { kind: "passkey", name: "Passkey", first: "Add a passkey",
    enabled: () => !!window.PublicKeyCredential, start: (e) => verbs.startAddPasskey(e) },
  { kind: "siwa", name: "Apple", first: "Add Apple",
    enabled: () => DOORS.apple, start: (e) => verbs.startAddApple(e) },
  { kind: "github", name: "GitHub", first: "Add GitHub",
    enabled: () => DOORS.github, start: (e) => verbs.startAddOidc("github", e) },
  { kind: "microsoft", name: "Microsoft", first: "Add Microsoft",
    enabled: () => DOORS.microsoft, start: (e) => verbs.startAddOidc("microsoft", e) },
  { kind: "google", name: "Google", first: "Add Google",
    enabled: () => DOORS.google, start: (e) => verbs.startAddGoogle(e) },
  { kind: "email", name: "Email", first: "Add email",
    enabled: () => DOORS.email, start: (e) => verbs.startAddEmail(e) },
];

// The step family is SERIAL card screens — one at a time, each with a back:
// the list, the confirm beat, add-email, add-passkey. (Add-Apple's "step" is
// the Apple journey itself.) showMethodsScreen swaps within the family;
// callers manage focus.
// (METHOD_SCREENS lives in homestate.js.)
export function showMethodsScreen(id) {
  closeRowMenu(false);
  for (const s of METHOD_SCREENS) $(s).classList.toggle("hidden", s !== id);
}

export function methodsStatus(msg, kind) {
  const el = $("methods-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
function confirmStatus(msg, kind) {
  const el = $("methods-confirm-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
export function emailStepStatus(msg, kind) {
  const el = $("methods-email-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}
export function passkeyStepStatus(msg, kind) {
  const el = $("methods-passkey-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// anchors is the last-fetched listing (GET /api/anchors) — renderMethods'
// input, and what the confirm step consults to pick a ceremony this account
// can actually run. armedRemove holds the row currently in its inline
// are-you-sure state, so re-renders keep it armed.
// (anchors lives in homestate.js.)
let armedRemove = "";
// (livePasskeys lives in homestate.js.)
function noteAnchors(list) {
  setLivePasskeys((list || []).filter((x) => x.kind === "passkey").map((x) => x.id));
}
export async function refreshLivePasskeys() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    noteAnchors(r.anchors);
  } catch { /* unknown stays unknown — the guards count every entry */ }
}
// pendingIntent is the change the confirm step interrupted, AS DATA — the one
// continuation system behind every confirm path. In-page ceremonies resume it
// from memory (payloads intact); the confirm-with-Apple round trip carries
// its intentToken through sessionStorage and the return leg resumes the same
// way. Shapes: { kind: "add-email" | "add-passkey" | "add-apple" }, { kind:
// "verify-email", email, code } (memory-only payload), { kind: "remove",
// anchorKind, id, armed }.
// (pendingIntent lives in homestate.js.)

// intentToken / parseIntentToken serialize a pending intent for the Apple
// confirmation's full-page round trip (sessionStorage, set-or-cleared per
// trip like the other markers). Only the change's IDENTITY rides — never a
// payload: a typed address/code stays in memory, so "verify-email" degrades
// to reopening the add-email step (the same mailed code can be retyped
// there), and a removal's passed are-you-sure is deliberately dropped (a
// reloaded page re-arms rather than auto-deleting). Anchor ids are
// base64url/hex, so ":" can't ambiguate the remove form.
function intentToken(intent) {
  if (!intent) return "";
  if (intent.kind === "remove") return "remove:" + intent.anchorKind + ":" + intent.id;
  if (intent.kind === "verify-email") return "add-email";
  if (intent.kind === "combine-finish") return ""; // the combine context is memory-only
  // 🤖 phrase intents carry where they started (only the kind + origin ride).
  if (/-phrase$/.test(intent.kind)) return intent.kind + ":" + (intent.from || "devices");
  return intent.kind; // add-email | add-passkey | add-apple
}
export function parseIntentToken(s) {
  if (["add-email", "add-passkey", "add-apple", "add-google", "add-microsoft", "add-github", "way-in", "start-fresh"].includes(s)) return { kind: s };
  const ph = /^(add|replace|make|remove)-phrase:(devices|vault|methods|way-in)$/.exec(s || "");
  if (ph) return ph[1] === "remove" ? { kind: "remove-phrase", from: ph[2], armed: false } : { kind: ph[1] + "-phrase", from: ph[2] };
  const m = /^remove:([^:]+):(.+)$/.exec(s || "");
  return m ? { kind: "remove", anchorKind: m[1], id: m[2] } : null;
}

// runIntent performs a parked change once a fresh proof is in hand. Callers
// guarantee the pocket is fresh; the intent decides its own navigation.
export function runIntent(intent, proof) {
  switch (intent.kind) {
    case "add-email": verbs.openMethodsEmailStep(); return;
    // 🤖 the sign-up step (homewayin.js): back to it, now with a fresh proof.
    case "way-in": for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden"); verbs.openWayIn(); return;
    // 🤖 Start fresh (homelockedout.js): on to making the phrase.
    case "start-fresh": for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden"); verbs.openLockedOut("phrase"); return;
    case "add-passkey": verbs.openMethodsPasskeyStep(); return;
    case "add-apple": verbs.startAddApple(null); return; // pocket is fresh — straight to Apple in link mode
    case "add-google": verbs.startAddOidc("google", null); return;
    case "add-microsoft": verbs.startAddOidc("microsoft", null); return;
    case "add-github": verbs.startAddOidc("github", null); return;
    // 🤖 phrase sign-in: the card opens (or, after a reload, the removal
    // re-arms rather than auto-deleting — the anchors rule).
    case "add-phrase": case "replace-phrase": case "make-phrase":
      setPhraseMakeFrom(intent.from || "devices");
      if (!canMakePhrase()) { for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden"); openDevices(); return; }
      openPhraseMake(intent.kind.replace("-phrase", ""));
      return;
    case "remove-phrase":
      for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden");
      openDevices();
      if (!canMakePhrase()) return;
      if (intent.armed === false) { setArmedPhraseRemove(true); renderPhraseGroup(); focusPhraseRow(); return; }
      doRemovePhrase(proof);
      return;
    case "verify-email":
      // In-memory only (never serialized): retry the exact typed code — it
      // survived, link mode gates on the proof BEFORE redeeming (email.go).
      backToMethodsList("", "", { reload: false });
      verbs.finishEmailAdd(intent.email, intent.code, proof);
      return;
    case "combine-finish":
      // In-memory only: the survivor's proof lapsed mid-combine; finish now.
      verbs.combineFinish(intent.movedSpaces || 0);
      return;
    case "remove": {
      const a = (anchors || []).find((x) => x.kind === intent.anchorKind && x.id === intent.id);
      backToMethodsList("", "", { reload: !a }); // row gone meanwhile → just the fresh list
      if (!a) return;
      if (intent.armed) {
        // The are-you-sure was passed right before an in-page confirm —
        // complete the removal.
        doRemoveAnchor(a, proof);
      } else {
        // The Apple round trip reloaded the page: the destructive tap stays
        // explicit — re-arm THAT row's are-you-sure instead of auto-deleting.
        armedRemove = intent.anchorKind + "/" + intent.id;
        renderMethods();
        focusMethodRow(armedRemove, "button.danger-ink");
      }
      return;
    }
  }
}

export async function openMethods() {
  verbs.hideVault();
  resetMethodsSteps();
  armedRemove = "";
  setPendingIntent(null);
  methodsStatus("");
  showMethodsScreen("methods");
  $("methods-title").focus(); // announce the step; rows load in beneath
  await loadAnchors();
}

export function closeMethods() {
  resetMethodsSteps();
  setPendingIntent(null);
  setCombine(null); // abandoning the flow touches neither account
  for (const s of METHOD_SCREENS) $(s).classList.add("hidden");
  // Back to whichever signed-in view this session actually has — anchor-born
  // sessions may still be sealed (no vault object to render).
  if (vault) verbs.showVault(); else verbs.showSealedVault();
}

// backToMethodsList returns from a sub-step (or finishes a flow) to the
// list, with the outcome line where the person lands.
export function backToMethodsList(msg, kind, { reload = true } = {}) {
  showMethodsScreen("methods");
  $("methods-title").focus();
  if (anchors) renderMethods(); // 🤖 what just changed shows now, not once the listing is back
  methodsStatus(msg || "", kind);
  if (reload) loadAnchors();
}

// resetMethodsSteps parks every sub-step — shared by open/close/sign-out so
// no half-finished round trip greets the next visit.
export function resetMethodsSteps() {
  // The confirm step.
  $("methods-confirm-phrase").classList.add("hidden");
  $("methods-cphrase").classList.add("hidden");
  $("methods-confirm-passkey").classList.add("hidden");
  $("methods-confirm-apple").classList.add("hidden");
  $("methods-confirm-google").classList.add("hidden");
  $("methods-confirm-microsoft").classList.add("hidden");
  $("methods-confirm-github").classList.add("hidden");
  $("methods-confirm-email").classList.add("hidden");
  $("methods-cemail").classList.add("hidden");
  $("methods-cemail-form").classList.remove("hidden");
  $("methods-cemail-code-form").classList.add("hidden");
  $("methods-cemail-addr").value = "";
  $("methods-cemail-code").value = "";
  confirmStatus("");
  // The add-email step.
  $("methods-email-form").classList.remove("hidden");
  $("methods-email-code-form").classList.add("hidden");
  $("methods-email-addr").value = "";
  $("methods-email-code").value = "";
  emailStepStatus("");
  // The add-passkey step.
  setPasskeyAddBegin(null);
  passkeyStepStatus("");
  // The combine step's stages + the 409 offer (the combine CONTEXT itself
  // survives — only closing the family or finishing clears it).
  $("combine-offer").classList.add("hidden");
  $("combine-prove").classList.add("hidden");
  $("combine-code").classList.add("hidden");
  $("combine-apple-go").classList.add("hidden");
  $("combine-oidc-go").classList.add("hidden");
  $("combine-code-input").value = "";
  $("combine-vault").classList.add("hidden");
  $("combine-unlock").classList.add("hidden");
  $("combine-skip").classList.add("hidden");
  $("combine-skip-confirm").classList.add("hidden");
  verbs.combineStatus("");
}

export async function loadAnchors() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    setAnchors(r.anchors || []);
    noteAnchors(anchors);
    renderMethods();
  } catch (e) {
    methodsStatus(e.message || "Couldn't load your sign-in options — try again.", "error");
  }
}

// methodAdded is the row's quiet second line — "added 12 Jul", year only
// when it isn't this year's.
export function methodAdded(ts) {
  if (!ts) return "";
  const d = new Date(ts * 1000);
  const opts = { day: "numeric", month: "short" };
  if (d.getFullYear() !== new Date().getFullYear()) opts.year = "numeric";
  return "added " + d.toLocaleDateString(undefined, opts);
}

// ---- method labels --------------------------------------------------------------

// A method row's human label ("personal", the email address) is E2EE state,
// never server metadata: vault.obj.methods = { "<kind>/<id>": { label } },
// keyed the way the anchors listing names rows, riding the sealed blob like
// space names do. Sealed sessions (no DEK) neither show nor offer labels.
let editingLabel = "";

function canLabel() { return !!(vault && dekKey); }

export function methodLabel(key) {
  const m = vault && vault.obj && vault.obj.methods;
  return (m && m[key] && m[key].label) || "";
}

async function setMethodLabel(key, label) {
  if (!canLabel()) return;
  const m = { ...(vault.obj.methods || {}) };
  if (label) m[key] = { label }; else delete m[key];
  if (Object.keys(m).length) vault.obj.methods = m; else delete vault.obj.methods;
  await verbs.saveVault();
}

// labelNewEmail stores a just-verified address as its anchor's label. The
// client can't compute the anchor id (that's the server's peppered blind
// index), so diff the listing: the email id that wasn't there before the
// add is the one just created.
export async function labelNewEmail(email) {
  if (!canLabel()) return;
  const before = new Set((anchors || []).filter((x) => x.kind === "email").map((x) => x.id));
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    const fresh = (r.anchors || []).filter((x) => x.kind === "email" && !before.has(x.id));
    if (fresh.length === 1) { await setMethodLabel("email/" + fresh[0].id, email); renderMethods(); }
  } catch { /* the label is a nicety — the anchor itself is already in */ }
}

function renderMethods() {
  closeRowMenu(false);
  const box = $("methods-list");
  box.textContent = "";
  if (anchors && anchors.length) {
    const ul = document.createElement("ul");
    ul.className = "methods";
    // 🤖 The phrase is managed in Ways to unlock (decision 7 keeps the two
    // lists apart) — its removal must re-seal the vault.
    for (const a of anchors) if (a.kind !== "phrase") ul.append(methodRow(a));
    box.append(ul);
  } else if (anchors) {
    // Can't normally happen (a signed-in account always has a way in) — a
    // racing removal from another device can strand a beat, though.
    box.append(emptyLine("No sign-in methods to show."));
  }
  renderMethodsAdd();
}

// renderMethodsAdd builds the big first-add buttons: one per LIVE kind with
// zero linked entries (a linked kind's add lives in its rows' kebab).
function renderMethodsAdd() {
  const box = $("methods-add");
  box.textContent = "";
  for (const k of METHOD_KINDS) {
    if (!k.enabled()) continue;
    if ((anchors || []).some((a) => a.kind === k.kind)) continue;
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "secondary";
    btn.textContent = k.first;
    const glyph = verbs.kindGlyph(k.kind);
    if (glyph) btn.prepend(glyph);
    btn.addEventListener("click", (e) => k.start(e));
    box.append(btn);
  }
}

// The same three dots as the account kebab (static, in-code SVG).
const KEBAB_SVG =
  '<svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true" fill="currentColor">' +
  '<circle cx="8" cy="3" r="1.5"/><circle cx="8" cy="8" r="1.5"/><circle cx="8" cy="13" r="1.5"/></svg>';

function methodRow(a) {
  const li = document.createElement("li");
  const key = a.kind + "/" + a.id;
  li.dataset.key = key;
  const def = METHOD_KINDS.find((k) => k.kind === a.kind);
  const label = def ? def.name : a.kind;
  const tag = methodLabel(key); // "" when unlabelled, or the vault is sealed
  const added = methodAdded(a.created_at);
  // A labelled row leads with the label — the distinguisher earns the bold
  // ("1Password Eleven key" over "Passkey · added 3 Jul"); unlabelled rows
  // keep the kind on top. The aria name reads in the same order.
  const longName = (tag ? tag + ", " + label : label) + (added ? ", " + added : "");

  const main = document.createElement("div");
  main.className = "method-main";
  const name = document.createElement("span");
  name.className = "method-name";
  name.textContent = tag || label;
  main.append(name);
  if (editingLabel === key) {
    main.append(labelEditor(key, tag, longName));
  } else {
    const subText = (tag ? [label, added] : [added]).filter(Boolean).join(" · ");
    if (subText) {
      const sub = document.createElement("span");
      sub.className = "method-added";
      sub.textContent = subText;
      main.append(sub);
    }
    if (a.kind === "passkey" && onlySignsIn(a.id)) main.append(signsOnlyBadge());
  }
  li.append(main);

  if (armedRemove === key) {
    // The inline are-you-sure beat (never a browser confirm()): the row's
    // own controls become the question.
    const yes = document.createElement("button");
    yes.type = "button";
    yes.className = "pill danger-ink";
    yes.textContent = "Remove";
    yes.setAttribute("aria-label", "Yes, remove " + longName);
    yes.addEventListener("click", () => {
      armedRemove = "";
      renderMethods(); // disarm before the (async) removal repaints
      focusMethodRow(key, "button"); // keep focus off <body> mid-flight
      performRemove(a);
    });
    const no = document.createElement("button");
    no.type = "button";
    no.className = "pill";
    no.textContent = "Keep";
    no.setAttribute("aria-label", "Keep " + longName);
    no.addEventListener("click", () => {
      armedRemove = "";
      renderMethods();
      focusMethodRow(key, "button");
    });
    li.append(yes, no);
  } else if (editingLabel !== key) {
    if (a.kind === "passkey") li.append(...fixButton(a.id, tag || label, "methods", methodsStatus));
    li.append(rowKebab(key, def, longName, a));
  }
  return li;
}

// The inline label editor (never a browser prompt): the row's sub-line
// becomes a small form. Enter saves, Escape or Cancel keeps the old label.
function labelEditor(key, current, longName) {
  const form = document.createElement("form");
  form.className = "label-edit";
  const input = document.createElement("input");
  input.type = "text";
  input.maxLength = 60;
  input.value = current;
  input.placeholder = "e.g. personal, work";
  input.setAttribute("aria-label", "Label for " + longName);
  const save = document.createElement("button");
  save.type = "submit";
  save.className = "pill";
  save.textContent = "Save";
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "pill";
  cancel.textContent = "Cancel";
  cancel.setAttribute("aria-label", "Cancel editing the label for " + longName);
  const done = () => { editingLabel = ""; renderMethods(); focusMethodRow(key, ".icon-kebab"); };
  form.addEventListener("submit", async (e) => {
    e.preventDefault();
    save.disabled = cancel.disabled = true;
    try {
      await setMethodLabel(key, input.value.trim());
      done();
    } catch {
      save.disabled = cancel.disabled = false;
      methodsStatus("Couldn’t save the label — try again.", "error");
    }
  });
  cancel.addEventListener("click", done);
  input.addEventListener("keydown", (e) => { if (e.key === "Escape") { e.stopPropagation(); done(); } });
  form.append(input, save, cancel);
  return form;
}

// rowKebab is the row's own menu — the account kebab's vocabulary scaled
// down: aria-haspopup/expanded, focus onto the first item, Escape and
// outside-click both close (the shared manager keeps one open at a time).
// It holds "Add another" (when the kind's door is live) and Remove.
function rowKebab(key, def, longName, a) {
  const wrap = document.createElement("div");
  wrap.className = "row-kebab-wrap";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "icon-kebab";
  btn.setAttribute("aria-haspopup", "menu");
  btn.setAttribute("aria-expanded", "false");
  btn.setAttribute("aria-label", "Options for " + longName);
  btn.innerHTML = KEBAB_SVG;
  const menu = document.createElement("div");
  menu.className = "menu-pop hidden";
  menu.setAttribute("role", "menu");
  menu.setAttribute("aria-label", "Options for " + longName);
  if (def && def.enabled()) {
    const add = document.createElement("button");
    add.type = "button";
    add.setAttribute("role", "menuitem");
    // Visibly just "Add another" — the row names the kind. The accessible
    // name carries it for menus read out of visual context ("Add another
    // Passkey"); label-in-name holds, the visible text is its prefix.
    add.textContent = "Add another";
    add.setAttribute("aria-label", "Add another " + (def.name || a.kind));
    add.addEventListener("click", (e) => { closeRowMenu(false); def.start(e); });
    menu.append(add);
  }
  if (canLabel()) {
    const lab = document.createElement("button");
    lab.type = "button";
    lab.setAttribute("role", "menuitem");
    lab.textContent = methodLabel(key) ? "Edit label" : "Add a label";
    lab.setAttribute("aria-label", (methodLabel(key) ? "Edit the label for " : "Add a label for ") + longName);
    lab.addEventListener("click", () => {
      closeRowMenu(false);
      editingLabel = key;
      armedRemove = "";
      renderMethods();
      focusMethodRow(key, "input");
    });
    menu.append(lab);
  }
  const rm = document.createElement("button");
  rm.type = "button";
  rm.setAttribute("role", "menuitem");
  rm.className = "danger-ink";
  rm.textContent = "Remove";
  rm.setAttribute("aria-label", "Remove " + longName);
  rm.addEventListener("click", () => {
    closeRowMenu(false);
    armedRemove = key;
    editingLabel = "";
    renderMethods();
    focusMethodRow(key, "button.danger-ink"); // the are-you-sure's Remove
  });
  menu.append(rm);
  btn.addEventListener("pointerdown", () => { rowMenuPointerOpen = true; });
  btn.addEventListener("click", () => toggleRowMenu(btn, menu));
  wrap.append(btn, menu);
  return wrap;
}

// One row menu open at a time, with the account menu's open/close manners
// (including its pointer-open focus-ring courtesy).
let openRowMenuState = null; // { btn, menu } | null
let rowMenuPointerOpen = false;
function toggleRowMenu(btn, menu) {
  if (openRowMenuState && openRowMenuState.menu === menu) { closeRowMenu(true); return; }
  closeRowMenu(false);
  menu.classList.toggle("pointer-open", rowMenuPointerOpen);
  rowMenuPointerOpen = false;
  menu.classList.remove("hidden");
  btn.setAttribute("aria-expanded", "true");
  openRowMenuState = { btn, menu };
  menu.querySelector('[role="menuitem"]').focus();
  addEventListener("pointerdown", rowMenuOutside, true);
  addEventListener("keydown", rowMenuKey, true);
}
function closeRowMenu(refocus) {
  if (!openRowMenuState) return;
  openRowMenuState.menu.classList.add("hidden");
  openRowMenuState.btn.setAttribute("aria-expanded", "false");
  if (refocus) openRowMenuState.btn.focus();
  openRowMenuState = null;
  removeEventListener("pointerdown", rowMenuOutside, true);
  removeEventListener("keydown", rowMenuKey, true);
}
function rowMenuOutside(e) {
  if (!e.target.closest || !e.target.closest(".row-kebab-wrap")) closeRowMenu(false);
}
function rowMenuKey(e) {
  if (e.key === "Escape") { e.preventDefault(); closeRowMenu(true); }
}

// focusMethodRow puts focus back where a re-render dropped it.
function focusMethodRow(key, selector) {
  for (const li of $("methods-list").querySelectorAll("li")) {
    if (li.dataset.key === key) { li.querySelector(selector)?.focus(); return; }
  }
}

// performRemove: a fresh proof first — SERIALLY, via the confirm step when
// the pocket is empty (list → confirm → back to the list → the DELETE) —
// then doRemoveAnchor. The server's refusals — notably the last-method 409
// ("that's the last way into this account…") — show inline, verbatim.
function performRemove(a) {
  const p = freshProof();
  if (p) { doRemoveAnchor(a, p); return; }
  // armed: the are-you-sure was just passed, so an in-page confirm completes
  // the removal; the round-trip serialization drops the flag on purpose.
  setPendingIntent({ kind: "remove", anchorKind: a.kind, id: a.id, armed: true });
  openMethodsConfirmStep();
}

async function doRemoveAnchor(a, proof) {
  methodsStatus("Removing…", "busy");
  try {
    if (a.kind === "passkey" && await passkeyIsLastUnlock(a.id)) {
      methodsStatus("That passkey is the only thing that can open your saved spaces. Add another way to unlock in Your devices first, then remove it.", "error");
      armedRemove = "";
      renderMethods();
      return;
    }
    await apiJSON("/api/anchors/" + encodeURIComponent(a.kind) + "/" + encodeURIComponent(a.id), {
      method: "DELETE",
      headers: { "X-Ceremony-Proof": proof },
    });
    methodsStatus("Removed.", "ok");
    // The wrap goes FIRST, awaited: the label save below seals this tab's
    // copy of the keys map, so it must already be the post-removal one or
    // it would write the dead wrap straight back.
    if (a.kind === "passkey") await dropPasskeyWrap(a.id);
    setMethodLabel(a.kind + "/" + a.id, "").catch(() => { /* orphaned label — harmless */ });
  } catch (e) {
    methodsStatus((e && e.message) || "Couldn't remove it.", "error");
  }
  await loadAnchors(); // either way — a refusal means the list needs truth
  // The focused row may just have vanished — never strand focus on <body>.
  if (document.activeElement === document.body) $("methods-title").focus();
}

// passkeyIsLastUnlock: would removing this passkey leave the saved list with
// nothing that can open it? The server only refuses removing the last way to
// SIGN IN; an account can sign in with Apple or email and still have its
// spaces locked under this one passkey (no browser key yet, or a removed
// device). Reads the header from the server when this tab is sealed — the
// keys map is cleartext, so no DEK is needed to count.
async function passkeyIsLastUnlock(id) {
  let keys = vault && vault.keys;
  if (!keys) {
    const got = await fetchBlob(state.token);
    if (!got) return false; // nothing saved, nothing to strand
    keys = unpackBlob(got.bytes).keys;
  }
  return strandsVault(keys, id, livePasskeys);
}

// dropPasskeyWrap removes a just-deleted passkey's wrap from the saved list —
// both this tab's copy (an account that has never saved anything has ONLY
// that copy, and its first save would write the dead wrap out) and the
// stored header (header-only, no DEK, so it works from a sealed tab). Best
// effort: a leftover wrap is inert, and the guards ignore it once the
// listing has refreshed.
async function dropPasskeyWrap(id) {
  if (vault && vault.keys && id in vault.keys && Object.keys(vault.keys).length > 1) {
    const next = { ...vault.keys };
    delete next[id];
    vault.keys = next;
  }
  try {
    const r = await verbs.removeKeyEntry(state.token, id);
    // 🤖 The new version only if this tab knows everything in it. If another
    // device had saved since, the next save must look at that first.
    if (r && vault) { vault.keys = r.keys; if (vault.version === r.from) vault.version = r.version; }
  } catch { /* inert leftover; livePasskeys already discounts it */ }
}

export function resumeIntent() {
  const intent = pendingIntent;
  setPendingIntent(null);
  const p = freshProof();
  if (intent && p) runIntent(intent, p);
}

// ---- the confirm step -----------------------------------------------------------

// The confirm rungs, in fallback order; last-used (the #1112 marker) is
// promoted to the front. Each rung answers "can this account actually run
// it" from the anchors listing — the server takes a fresh proof from ANY
// door equally (stateless.go's ceremonyUser), so the step offers every one
// the account has, never passkey-or-bust. Apple doubles as the fallback for
// an account whose listing hasn't loaded (the pre-anchors shape).
const CONFIRM_RUNGS = ["passkey", "apple", "google", "microsoft", "github", "email", "phrase"];
function confirmRungAvailable(rung) {
  if (rung === "phrase") return accountHasPhrase(); // 🤖 a phrase-only account's one rung
  const kinds = new Set((anchors || []).map((x) => x.kind));
  if (rung === "passkey") return !!window.PublicKeyCredential && kinds.has("passkey");
  if (rung === "apple") return DOORS.apple && kinds.has("siwa");
  // google | microsoft | github | email — anchor kinds verbatim, gated by the
  // door being LIVE on this build (a dark door can't run its ceremony).
  return DOORS[rung] && kinds.has(rung);
}

// openMethodsConfirmStep is the serial "it's really you" screen, FIRST
// whenever an action needs a proof the pocket doesn't hold. Every door the
// account has shows, last-used first; the email rung unfolds into its code
// mini-form (immediately when it's the only rung — no pointless extra tap).
export function openMethodsConfirmStep(note) {
  resetMethodsSteps(); // fresh forms; the parked change rides pendingIntent
  showMethodsScreen("methods-confirm");
  let rungs = CONFIRM_RUNGS.filter(confirmRungAvailable);
  if (!rungs.length) rungs = ["apple"];
  let last = "";
  try { last = localStorage.getItem("home_last_signin") || ""; } catch { /* fallback order stands */ }
  if (rungs.includes(last)) rungs = [last, ...rungs.filter((r) => r !== last)];
  const btns = {
    passkey: $("methods-confirm-passkey"), apple: $("methods-confirm-apple"),
    google: $("methods-confirm-google"), microsoft: $("methods-confirm-microsoft"),
    github: $("methods-confirm-github"), email: $("methods-confirm-email"),
    phrase: $("methods-confirm-phrase"),
  };
  for (const [rung, btn] of Object.entries(btns)) btn.classList.toggle("hidden", !rungs.includes(rung));
  // DOM order is focus order — append MOVES the wired nodes into rung order.
  for (const rung of rungs) $("methods-confirm-actions").append(btns[rung]);
  const why = $("methods-confirm-why");
  if (note) confirmStatus(note, "error");
  if (rungs.length === 1 && rungs[0] === "phrase") {
    // 🤖 The one rung is the phrase: straight to its field.
    why.textContent = "Changing your sign-in options needs a quick check — confirm it's you and you'll carry straight on.";
    openConfirmPhrase();
  } else if (rungs.length === 1 && rungs[0] === "email") {
    btns.email.classList.add("hidden"); // the one rung — straight to its form
    why.textContent = "Changing your sign-in options needs a quick check — enter the email address you sign in with and we'll send a code.";
    $("methods-cemail").classList.remove("hidden");
    $("methods-cemail-addr").focus();
  } else {
    why.textContent = rungs.length === 1
      ? "Changing your sign-in options needs a quick check — confirm it's you and you'll carry straight on."
      : "Changing your sign-in options needs a quick check — confirm it's you with any of these and you'll carry straight on.";
    btns[rungs[0]].focus();
  }
}

// The email rung's tap unfolds the code mini-form in place — the other
// rungs stay, so a mind-change needs no back-and-forth.
export function confirmMethodsEmail() {
  $("methods-confirm-email").classList.add("hidden");
  $("methods-cemail").classList.remove("hidden");
  $("methods-cemail-addr").focus();
}

export async function confirmMethodsPasskey() {
  const btn = $("methods-confirm-passkey");
  btn.disabled = true;
  confirmStatus("Confirming it’s you…", "busy");
  try {
    // Only the proof is kept — this tab's session stays as it is (picking a
    // different account's passkey just makes the follow-on call miss, said
    // inline on the list). 🤖 The passkey gets its own way into the saved list
    // if it has none, and only if it's this account's (homepasskeyentry.js).
    const used = await runLogin(loginBegin);
    noteProof(used.proof);
    passkeyUsed(used);
    resumeIntent();
  } catch (e) {
    confirmStatus(friendlyCeremonyError(e, "signin").message, "error");
  } finally {
    verbs.prefetchLogin(); // ceremony options are single-use — ready the next
    btn.disabled = false;
  }
}

export function confirmMethodsApple(e) {
  // A fresh Apple sign-in mints the proof (finishSiwa pockets it); the
  // markers route the return leg straight back into the flow: methodsReturn
  // lands on the step family, and the serialized intent RESUMES the parked
  // change (the add step opens, a removal re-arms) instead of the bare list.
  const intent = intentToken(pendingIntent);
  setPendingIntent(null); // payloads can't survive the navigation; the token rides
  verbs.startAppleSignIn(e, { methodsReturn: true, intent });
}

// confirmMethodsOidc — the Apple confirm through an OIDC web door: the same
// marker-routed round trip (finishOidc pockets the proof, methodsReturn
// lands back on the step family, the intent resumes). select_account so a
// person with several provider accounts can pick the linked one.
export function confirmMethodsOidc(provider, e) {
  const intent = intentToken(pendingIntent);
  setPendingIntent(null); // payloads can't survive the navigation; the token rides
  verbs.startOidcSignIn(provider, e, { methodsReturn: true, intent, select: true });
}

// The confirm step's email re-verify: the same two-step form as the door,
// but the answer's TOKEN is deliberately dropped — the proof is the point,
// and this tab keeps the session it already has.
export async function cemailSend(e) {
  e.preventDefault();
  const email = $("methods-cemail-addr").value.trim();
  const btn = $("methods-cemail-send");
  btn.disabled = true;
  btn.classList.add("loading");
  confirmStatus("Sending your code…", "busy");
  const spinFloor = new Promise((r) => setTimeout(r, 900)); // same floor as the door
  try {
    await Promise.all([apiJSON("/api/email/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email }),
    }), spinFloor]);
    confirmStatus("Check your email for a 6-digit code.", "");
    $("methods-cemail-form").classList.add("hidden");
    $("methods-cemail-code-form").classList.remove("hidden");
    $("methods-cemail-code").focus();
  } catch (err) {
    confirmStatus(err.message || "Couldn’t send the code — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

export async function cemailVerify(e) {
  e.preventDefault();
  const email = $("methods-cemail-addr").value.trim();
  const code = $("methods-cemail-code").value.trim();
  const btn = $("methods-cemail-verify");
  btn.disabled = true;
  btn.classList.add("loading");
  confirmStatus("Checking your code…", "busy");
  try {
    const res = await apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email, code }),
    });
    noteProof(res.proof);
    resumeIntent();
  } catch (err) {
    confirmStatus(err.message || "That code didn’t work — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

// 🤖 Sign-out clears the armed removal from home.js (signOut).
export function setArmedRemove(v) { armedRemove = v; }

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  // Sign-in options (issue #1098): the kebab's serial step family. The list's
  // own controls (row kebabs, first-add buttons) are wired per render.
  $("how-signin").addEventListener("click", () => { verbs.closeAccountMenu(false); openMethods(); });
  $("methods-back").addEventListener("click", closeMethods);
  $("methods-confirm-back").addEventListener("click", () => {
    const kind = pendingIntent ? pendingIntent.kind : "";
    const from = kind === "way-in" || kind === "start-fresh" ? kind : /-phrase$/.test(kind) ? (pendingIntent.from || "devices") : "";
    setPendingIntent(null); // backing out cancels the parked change
    // 🤖 A phrase change came from Ways to unlock or the spaces list — back there.
    if (from === "devices" || from === "vault" || from === "way-in" || from === "start-fresh") {
      for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden");
      if (from === "devices") openDevices(); else if (from === "way-in") verbs.openWayIn(); else if (from === "start-fresh") verbs.openLockedOut("fresh"); else verbs.showVault();
      return;
    }
    backToMethodsList("", "", { reload: false });
  });
  $("methods-confirm-passkey").addEventListener("click", confirmMethodsPasskey);
  $("methods-confirm-apple").addEventListener("click", confirmMethodsApple);
  $("methods-confirm-google").addEventListener("click", (e) => confirmMethodsOidc("google", e));
  $("methods-confirm-microsoft").addEventListener("click", (e) => confirmMethodsOidc("microsoft", e));
  $("methods-confirm-github").addEventListener("click", (e) => confirmMethodsOidc("github", e));
  $("methods-confirm-email").addEventListener("click", confirmMethodsEmail);
  $("methods-cemail-form").addEventListener("submit", cemailSend);
  $("methods-cemail-code-form").addEventListener("submit", cemailVerify);
}
