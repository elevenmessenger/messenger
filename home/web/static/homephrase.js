// 🤖 homephrase.js: phrase sign-in on the home page, split out of home.js
// (docs/home-modules.md, slice 5). The five phrase sections move together
// because they write each other's state: the phrase door and the sealed
// card's phrase option (signing in / unlocking with a phrase), the confirm
// step's phrase rung, making (and replacing) a phrase with the card, and the
// phrase's row in Ways to unlock (with the password-manager group). The
// crypto and server calls stay in phrase.js / phraseauth.js; the UI copy in
// phrasecopy.js.
//
// Eager: the phrase door can be the signed-out card's primary door.
// Shared state comes from homestate.js; the home.js behaviours it calls back
// into come through homeverbs.js.
import { openBlob, sealBlob, unpackBlob } from "/static/crypto.js";
import { keyEntryKind, unlockCount } from "/static/devicekey.js";
import { apiJSON, checkRemoved, fetchBlob, putBlob } from "/static/backup-core.js";
import {
  PHRASE_ENTRY, derivePhrase, wrapDEKForPhrase, unwrapDEKWithPhrase, hasPhraseEntry,
  withPhraseWrap, withoutPhrase, phraseAddedAt, newAccountTag, accountTagOf, phraseUsername,
} from "/static/phrase.js";
import { phraseLogin, phraseRegisterer, phraseRemove, phraseError } from "/static/phraseauth.js";
import { mountPhraseCard, mountPhraseEntry } from "/static/phrasecard.js";
import { loadWordList } from "/static/phrasewords.js";
import { h } from "/static/dom.js";
import { t as pt } from "/static/phrasecopy.js";
import { waysBack } from "/static/lockedout.js";
import { lt } from "/static/lockoutcopy.js";
import {
  state, vault, dekKey, device, setVault, setDekKey, METHOD_SCREENS, anchors, setAnchors, setLivePasskeys,
  pendingIntent, setPendingIntent, passkeyFlavour, setPasskeyFlavour,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";

const $ = (id) => document.getElementById(id);

// ---- 🤖 phrase sign-in (phrase.js, phraseauth.js, phrasecard.js) -----------------
//
// A generated word phrase is one more way in, with both jobs: a DOOR (it
// signs in and mints a ceremony proof, like every other door — phrase.go)
// and a KEY (its KEK wraps the DEK as the vault's "phrase/v1" entry). The
// screens follow the signed-off mockups (docs/onboarding-flows/phrase):
//   A/D  "Use a secure phrase" in the all-ways step (or leading, last-used)
//   F    the sealed card's phrase unlock — only when the vault has a wrap
//   G    Ways to unlock: add / replace / remove
//   B/C  the make → save card
//   E/H  the nudges: a key that can't unlock, and "only this browser"
// The phrase, the seed, the signing key and the KEK never leave this tab
// and are never stored; every use re-derives (PBKDF2-600k) and drops.
//
// ONE entry form serves every place a phrase is typed — the main card when
// it leads, the door step, the sealed card, the confirm step — and moves
// between them; phraseEntryMode says which job a submit does.

// Every phrase call reports a removed session the same way as everything
// else here (sessionreuse.js), then goes on as a plain fetch.
const phraseDeps = {
  fetch: async (...a) => { const r = await fetch(...a); checkRemoved(r); return r; },
};

let phraseEntry = null;    // the mounted entry form (mountPhraseEntry)
let phraseEntryMode = "door"; // "door" | "sealed" | "confirm"
let phraseCard = null;     // the mounted make card (mountPhraseCard), per opening
let phraseMakeFrom = "devices"; // where Back / Done return: "devices" | "vault" | "methods" | "way-in" | "fresh"
const NOTHING_READ = { phrase: false, passkey: null, passkeys: [], ways: null, failed: false };
export let sealedInfo = NOTHING_READ; // what the locked list's keys map offers
// 🤖 Passkeys that signed in here but couldn't open the list: credential id (no
// secret: home_cred is one too) to "noKey", the list had no key for it, or
// "wrongKey", it had one that didn't open here. Kept for the tab, so a reload
// remembers.
const TRIED_KEY = "home_tried";
let armedPhraseRemove = false;
const PHRASE_PROOF_MIN_MS = 3 * 60 * 1000; // a card opens only with this much proof left

function userError(msg) {
  const e = new Error(msg);
  e.userMessage = msg;
  return e;
}

// moveEntry parks the one entry form in a slot and says what it's for.
function moveEntry(slotId, mode) {
  phraseEntryMode = mode;
  $(slotId).append($("phrase-entry"));
  phraseEntry.reset();
}

export function mountPhraseEntryOnce() {
  if (phraseEntry) return;
  phraseEntry = mountPhraseEntry($("phrase-entry"), {
    device: "browser",
    onSubmit: (canonical) => {
      if (phraseEntryMode === "sealed") return unlockSealedWithPhrase(canonical);
      if (phraseEntryMode === "confirm") return confirmWithPhrase(canonical);
      return signInWithPhrase(canonical);
    },
  });
}

// A meaningful arrival earns a beat (700–1200ms): the remembered line reads
// before the list replaces it.
const PHRASE_BEAT_MS = 900;
const beat = () => new Promise((r) => setTimeout(r, PHRASE_BEAT_MS));

// The door (A, D): sign in with the phrase, then open the list with its wrap.
async function signInWithPhrase(canonical) {
  verbs.setSignedOutBusy(true);
  try {
    const derived = await derivePhrase(canonical);
    const res = await phraseLogin(derived, phraseDeps);
    state.token = res.token;
    verbs.noteProof(res.proof);
    verbs.markSignedIn("phrase");
    verbs.persistSession(res.token, "phrase");
    setDekKey(null);
    const got = await fetchBlob(res.token);
    let opened = false;
    if (got) {
      const keys = unpackBlob(got.bytes).keys;
      if (hasPhraseEntry(keys)) {
        try {
          const dek = await unwrapDEKWithPhrase(keys[PHRASE_ENTRY], derived.kek);
          const o = await openBlob(got.bytes, dek);
          await verbs.adoptDEK(dek); // a phrase wrap can't be forged without the phrase
          setVault({ obj: o.obj, keys: o.keys, version: got.version });
          opened = true;
        } catch { /* a wrap this phrase can't open — fall through to this browser's own */ }
      }
      if (!opened) opened = await verbs.openWithThisDevice(got);
    }
    await beat();
    verbs.setSignedOutBusy(false);
    resetPhraseStep();
    if (!got) { await verbs.startFreshVault(null); verbs.showVault(); return; }
    if (!opened) { setVault(null); verbs.showSealedVault(); return; }
    verbs.showVault();
    verbs.vaultStatus(pt("signin.remembered", { device: "browser" }), "ok");
    verbs.ensureDeviceWrap({ explicit: true }).then(verbs.showVaultIfVisible).catch(() => {});
  } catch (e) {
    verbs.setSignedOutBusy(false);
    throw e;
  }
}

export function openPhraseStep() {
  mountPhraseEntryOnce();
  verbs.resetOtherWays();
  $("signed-out").classList.add("hidden");
  $("reassure").classList.add("hidden");
  verbs.setStatus("");
  moveEntry("phrase-step-slot", "door");
  $("phrase-step").classList.remove("hidden");
  phraseEntry.focus();
}

export function closePhraseStep() {
  resetPhraseStep();
  verbs.openOtherWays();
  $("otherways-phrase").focus();
}

export function resetPhraseStep() {
  $("phrase-step").classList.add("hidden");
}

// composePhraseDoor: when the phrase is this browser's last-used door, the
// field itself leads the main card (the mockup's "Last used: Phrase").
export function composePhraseDoor(primary) {
  const slot = $("phrase-door-main");
  const leads = primary === "phrase";
  slot.classList.toggle("hidden", !leads);
  if (leads) { mountPhraseEntryOnce(); moveEntry("phrase-door-main", "door"); }
}

// ---- F: the locked card --------------------------------------------------------

// paintSealedOptions reads which ways in this account has, for the locked card
// (lockedscreen.js) and the join's unlock step. The phrase counts only when the
// SERVER lists one (decision 4: its one bit of truth) AND the vault carries its
// wrap (what the unlock needs). `ways` null = still reading; `failed` = the
// list couldn't be fetched. What we knew stays up while it's read again.
export async function paintSealedOptions() {
  sealedInfo = { ...sealedInfo, failed: false };
  verbs.paintNewDevice();
  try {
    if (!state.token) return;
    const [got] = await Promise.all([fetchBlob(state.token), ensureAnchorsFresh()]);
    if (!got) throw new Error("no saved list");
    const keys = unpackBlob(got.bytes).keys;
    sealedInfo = {
      phrase: serverHasPhrase() && hasPhraseEntry(keys),
      passkey: Object.keys(keys).some((k) => keyEntryKind(k) === "passkey"),
      passkeys: Object.keys(keys).filter((k) => keyEntryKind(k) === "passkey"),
      ways: waysBack({ keys, anchors, webauthn: !!window.PublicKeyCredential, tried: triedKeys() }),
      failed: false,
    };
  } catch { sealedInfo = { ...sealedInfo, failed: true }; } // offline, or removed
  verbs.paintNewDevice();
}

// 🤖 passkeyTried: what using a passkey here showed about THIS list, or "".
// "wrongKey": it has a key to the list that didn't open it, so asking for it
// again isn't the way to lead. It may work in another browser, so it's never
// treated as gone. "noKey": it only signs in, and still has no key.
export function passkeyTried() {
  const tried = readTried(), ids = Object.keys(tried);
  if (triedKeys().some((id) => sealedInfo.passkeys.includes(id))) return "wrongKey";
  return ids.some((id) => !sealedInfo.passkeys.includes(id)) ? "noKey" : "";
}
// triedKeys: the ones whose key to the list didn't open it here.
export function triedKeys() {
  const tried = readTried();
  return Object.keys(tried).filter((id) => tried[id] === "wrongKey");
}
function readTried() {
  try {
    const t = JSON.parse(sessionStorage.getItem(TRIED_KEY));
    return t && !Array.isArray(t) ? t : {};
  } catch { return {}; }
}
export function notePasskeyTried(credId, why) {
  try { sessionStorage.setItem(TRIED_KEY, JSON.stringify({ ...readTried(), [credId]: why })); } catch { /* it leads again */ }
}

// serverHasPhrase: the anchors listing's phrase row (anchors.go) — the
// server's word, not a guess from the vault header.
export function serverHasPhrase() {
  return !!(anchors && anchors.some((a) => a.kind === "phrase"));
}

// ensureAnchorsFresh reloads the anchors listing (quietly).
export async function ensureAnchorsFresh() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    setAnchors(r.anchors || []);
    setLivePasskeys((r.anchors || []).filter((x) => x.kind === "passkey").map((x) => x.id));
  } catch { /* the last listing (or none) stands */ }
}

export function openSealedPhrase() {
  mountPhraseEntryOnce();
  moveEntry("sealed-phrase-slot", "sealed");
  $("sealed-phrase-slot").classList.remove("hidden");
  $("sealed-phrase-cancel").classList.remove("hidden");
  verbs.paintNewDevice();
  phraseEntry.focus();
}

export function closeSealedPhrase() {
  // 🤖 Opened from a join's unlock step: back there, where "Not now" is.
  if (verbs.joinReturnURL()) { verbs.showSealedVault(); return; }
  $("sealed-phrase-slot").classList.add("hidden");
  $("sealed-phrase-cancel").classList.add("hidden");
  verbs.paintNewDevice();
  $("locked-go").focus();
}

// unlockSealedWithPhrase opens THIS account's stored vault with the phrase —
// no server call beyond the blob read: the wrap opening IS the check (and a
// phrase wrap can't be forged without the phrase, so the DEK it yields is
// trusted like a passkey's). Wrong phrases count down locally the same way
// the door does (phrasecard.js).
async function unlockSealedWithPhrase(canonical) {
  const got = await fetchBlob(state.token);
  const keys = got ? unpackBlob(got.bytes).keys : {};
  if (!got || !hasPhraseEntry(keys)) throw phraseError("not-matched");
  const derived = await derivePhrase(canonical);
  let dek;
  try {
    dek = await unwrapDEKWithPhrase(keys[PHRASE_ENTRY], derived.kek);
  } catch {
    throw phraseError("not-matched");
  }
  const o = await openBlob(got.bytes, dek);
  await verbs.adoptDEK(dek);
  setVault({ obj: o.obj, keys: o.keys, version: got.version });
  await beat();
  $("sealed-phrase-slot").classList.add("hidden");
  $("sealed-phrase-cancel").classList.add("hidden");
  verbs.showVault();
  verbs.vaultStatus(pt("signin.remembered", { device: "browser" }), "ok");
  verbs.ensureDeviceWrap({ explicit: true }).then(verbs.showVaultIfVisible).catch(() => {});
}

// ---- the confirm step's phrase rung --------------------------------------------

// confirmWithPhrase: a fresh phrase sign-in, keeping ONLY its proof (the
// tab's session stays as it is — exactly the passkey rung's rule).
async function confirmWithPhrase(canonical) {
  const derived = await derivePhrase(canonical);
  const { proof } = await phraseLogin(derived, phraseDeps);
  verbs.noteProof(proof);
  $("methods-cphrase").classList.add("hidden");
  verbs.resumeIntent();
}

export function openConfirmPhrase() {
  mountPhraseEntryOnce();
  $("methods-confirm-phrase").classList.add("hidden");
  moveEntry("methods-cphrase", "confirm");
  $("methods-cphrase").classList.remove("hidden");
  phraseEntry.focus();
}

// accountHasPhrase: the server's listing decides (one bit of documented
// metadata); before it has loaded, an open vault's wrap stands in.
export function accountHasPhrase() {
  if (anchors) return serverHasPhrase();
  return !!(vault && hasPhraseEntry(vault.keys)) || sealedInfo.phrase;
}

// ---- B/C: making a phrase --------------------------------------------------------

// canMakePhrase: only where the spaces are already open AND saved — a
// phrase is another key to the same lock, so the lock must be open to cut
// it, and the server takes the phrase only with the vault write that
// carries its wrap.
export function canMakePhrase() {
  return !!(vault && dekKey && vault.version !== "0");
}

// startPhrase is every "Make a phrase" / "Add a phrase" / "Replace your
// phrase": adding a way in needs a fresh proof (phrase.go — a link token
// alone never may), so the confirm step runs first when the pocket can't
// cover the time it takes to make one.
export async function startPhrase(mode, from) {
  phraseMakeFrom = from;
  if (!canMakePhrase()) return;
  loadWordList().catch(() => {}); // 🤖 fetch the word list while the proof step runs
  if (verbs.freshProofFor(PHRASE_PROOF_MIN_MS)) { openPhraseMake(mode); return; }
  await ensureAnchorsForConfirm();
  verbs.hideVault();
  $("devices").classList.add("hidden");
  setPendingIntent({ kind: mode + "-phrase", from });
  verbs.openMethodsConfirmStep();
}

// ensureAnchorsForConfirm: the confirm step offers the doors this account
// actually has (its anchors listing) — load it when nothing has yet, so a
// phrase change from the spaces list or Ways to unlock never sees the
// Apple-only fallback.
async function ensureAnchorsForConfirm() {
  if (anchors) return;
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    setAnchors(r.anchors || []);
  } catch { /* the confirm step's own fallback stands */ }
}

// The account's password-manager tag (phrase.js newAccountTag) — kept from
// the vault, or made now and saved with the phrase.
let pendingAccountTag = "";
export function phraseAccountTag() {
  const have = accountTagOf(vault && vault.obj);
  if (have) return have;
  if (!pendingAccountTag) pendingAccountTag = newAccountTag();
  return pendingAccountTag;
}

export async function openPhraseMake(mode, from = phraseMakeFrom) {
  phraseMakeFrom = from;
  verbs.hideVault();
  for (const s of METHOD_SCREENS) $(s).classList.add("hidden");
  $("devices").classList.add("hidden");
  const title = $("phrase-make-title");
  const titled = mode === "add" || mode === "replace";
  title.classList.toggle("hidden", !titled);
  title.textContent = mode === "replace" ? pt("manage.replace") : titled ? pt("manage.add") : "";
  $("phrase-replace-note").classList.toggle("hidden", mode !== "replace");
  $("phrase-make-back").setAttribute("aria-label",
    phraseMakeFrom === "way-in" || phraseMakeFrom === "fresh" ? "Back" : phraseMakeFrom === "vault" ? "Back to your spaces" : phraseMakeFrom === "methods" ? "Back to sign-in options" : "Back to ways to unlock");
  $("phrase-make").classList.remove("hidden");
  // 🤖 The word list loads on demand (phrasewords.js loadWordList); usually
  // startPhrase has already fetched it. If it can't load, say so in place of
  // the card rather than show one that can't draw words. Back still works.
  try {
    await loadWordList();
  } catch {
    $("phrase-card").replaceChildren(h("p", { class: "status error" },
      "Couldn’t load what’s needed to make a phrase. Check your connection, then go back and try again."));
    return;
  }
  // 🤖 From the sign-up step the card's last button says where it leads.
  // Start fresh saves a new list instead of re-sealing the open one.
  const extra = phraseMakeFrom === "way-in" ? (await import("/static/homewayin.js")).phraseOptions()
    : phraseMakeFrom === "fresh" ? (await import("/static/homelockedout.js")).phraseOptions() : {};
  if ($("phrase-make").classList.contains("hidden")) return; // Back was pressed while it loaded
  phraseCard = mountPhraseCard($("phrase-card"), {
    heading: titled ? "h3" : "h2",
    username: phraseUsername(pt("save.username"), phraseAccountTag()),
    onSave: savePhrase,
    ...extra,
    onDone: () => closePhraseMake(true),
  });
  if (titled) title.focus(); else phraseCard.focus();
}

export function closePhraseMake(saved) {
  $("phrase-make").classList.add("hidden");
  $("phrase-card").replaceChildren();
  phraseCard = null;
  if (phraseMakeFrom === "way-in") {
    if (saved) import("/static/homewayin.js").then((m) => m.phraseSaved()); else verbs.openWayIn();
  } else if (phraseMakeFrom === "fresh") {
    if (saved) import("/static/homelockedout.js").then((m) => m.phraseSaved()); else verbs.openLockedOut("fresh");
  } else if (phraseMakeFrom === "methods") {
    verbs.showMethodsScreen("methods");
    $("methods-title").focus();
    verbs.loadAnchors();
  } else if (phraseMakeFrom === "vault") {
    verbs.showVault();
    $("account-menu-btn").focus();
  } else {
    verbs.openDevices();
    if (saved) devicesFlash(pt("save.done"));
  }
}

// savePhrase: derive, wrap the DEK under the phrase KEK, and register the
// phrase WITH the vault write that carries its wrap (one server step —
// phrase.go). Re-read and re-applied on a save race, so another device's
// save is never lost to it.
async function savePhrase(canonical) {
  const proof = verbs.freshProof();
  if (!proof) throw userError("That took a little while — confirm it’s you again, then make your phrase.");
  const derived = await derivePhrase(canonical);
  const wrap = await wrapDEKForPhrase(dekKey, derived.kek);
  const tag = phraseAccountTag();
  const registerer = await phraseRegisterer(derived, phraseDeps);
  try {
    for (let attempt = 0; attempt < 3; attempt++) {
      const got = await fetchBlob(state.token);
      if (!got) throw userError("Your spaces aren’t saved yet — save one first, then make your phrase.");
      const o = await openBlob(got.bytes, dekKey);
      const next = withPhraseWrap({ obj: o.obj, keys: o.keys }, wrap, Date.now(), tag);
      const sealed = await sealBlob(next.obj, dekKey, next.keys);
      try {
        const { version } = await registerer.register({ token: state.token, proof, blob: sealed, ifMatch: got.version });
        setVault({ obj: next.obj, keys: next.keys, version });
        pendingAccountTag = "";
        setAnchors(null); // the listing now has a phrase row — re-read when next needed
        return;
      } catch (e) {
        if (e && e.code === "vault-changed") continue;
        if (e && e.code === "confirm") throw userError("That took a little while — confirm it’s you again, then make your phrase.");
        if (e && e.code === "phrase-taken") throw userError("That phrase can’t be used — go back and swap a word.");
        throw e;
      }
    }
    throw userError("Couldn’t save your phrase — try again.");
  } finally {
    registerer.done(); // the signing seed is zeroed whatever happened
  }
}

// ---- G: the phrase in Ways to unlock ------------------------------------------------

export function devicesFlash(msg) {
  const el = $("devices-flash");
  el.textContent = msg || "";
  el.className = "status" + (msg ? " ok" : "");
}

function fmtPhraseDate(ms) {
  const d = new Date(ms);
  const opts = { day: "numeric", month: "short" };
  if (d.getFullYear() !== new Date().getFullYear()) opts.year = "numeric";
  return d.toLocaleDateString(undefined, opts);
}

export function renderPhraseGroup() {
  const list = $("wu-phrase-list");
  list.textContent = "";
  const has = accountHasPhrase();
  const ul = document.createElement("ul");
  ul.className = "methods";
  const li = document.createElement("li");
  li.dataset.key = "phrase";
  const main = document.createElement("div");
  main.className = "method-main";
  const name = document.createElement("span");
  name.className = "method-name";
  name.textContent = pt("manage.phrase");
  const sub = document.createElement("span");
  sub.className = "method-added";
  const added = has && vault ? phraseAddedAt(vault.obj) : 0; // a locked list doesn't say when
  sub.textContent = has
    ? (added ? pt("manage.phrase.set", { date: fmtPhraseDate(added) }) : "Opens your spaces on any device.")
    : pt("manage.phrase.none");
  main.append(name, sub);
  li.append(main);
  if (has && canMakePhrase()) {
    if (armedPhraseRemove) {
      li.classList.add("armed");
      const why = document.createElement("p");
      why.className = "row-confirm";
      why.id = "phrase-remove-confirm";
      why.textContent = "Remove your phrase? It will stop signing you in and stop opening your spaces.";
      const yes = document.createElement("button");
      yes.type = "button";
      yes.className = "pill danger-ink";
      yes.textContent = "Remove";
      yes.setAttribute("aria-label", "Yes, remove your phrase");
      yes.setAttribute("aria-describedby", why.id);
      yes.addEventListener("click", () => startRemovePhrase());
      const no = document.createElement("button");
      no.type = "button";
      no.className = "pill";
      no.textContent = "Keep";
      no.setAttribute("aria-label", "Keep your phrase");
      no.addEventListener("click", () => { armedPhraseRemove = false; renderPhraseGroup(); focusPhraseRow(); });
      li.append(yes, no, why);
    } else {
      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "pill";
      rm.textContent = "Remove";
      rm.setAttribute("aria-label", "Remove your phrase");
      rm.addEventListener("click", () => { armedPhraseRemove = true; renderPhraseGroup(); focusPhraseRow(); });
      li.append(rm);
    }
  }
  ul.append(li);
  list.append(ul);
  const go = $("wu-phrase-go");
  go.textContent = pt(has ? "manage.replace" : "manage.add");
  go.classList.toggle("hidden", !canMakePhrase());
}

export function focusPhraseRow() {
  const b = $("wu-phrase-list").querySelector("button");
  if (b) b.focus(); else $("devices-title").focus();
}

// The password-manager group: every key the account has saved in a manager
// (its sign-in methods' passkeys), marked by what it can do — open the
// spaces (a wrap in the vault) or only sign in (no PRF). Names come from
// the encrypted method labels; the plain fallback never says "passkey".
let pmAnchors = null;
export async function loadPmAnchors() {
  try {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + state.token } });
    setAnchors(r.anchors || []); // the confirm step reads the same listing
    pmAnchors = anchors.filter((a) => a.kind === "passkey");
  } catch { /* offline: the last listing (or none) stands */ }
  if (!$("devices").classList.contains("hidden")) { renderPmGroup(); renderPhraseGroup(); }
}

export function renderPmGroup() {
  const keys = (vault && vault.keys) || {};
  const ids = new Set((pmAnchors || []).map((a) => a.id));
  for (const k of Object.keys(keys)) if (keyEntryKind(k) === "passkey") ids.add(k);
  const box = $("wu-pm-list");
  box.textContent = "";
  $("wu-pm").classList.toggle("hidden", !ids.size && !$("wu-pm-status").textContent);
  if (!ids.size) return;
  const ul = document.createElement("ul");
  ul.className = "methods";
  for (const id of ids) {
    const opens = !!keys[id];
    const li = document.createElement("li");
    const main = document.createElement("div");
    main.className = "method-main";
    const name = document.createElement("span");
    name.className = "method-name";
    name.textContent = verbs.methodLabel("passkey/" + id) || "A key in your password manager";
    const badge = document.createElement("span");
    badge.className = "method-added wu-badge " + (opens ? "opens" : "signs");
    const glyph = document.createElement("span");
    glyph.setAttribute("aria-hidden", "true");
    glyph.textContent = opens ? "✓" : "ⓘ";
    badge.append(glyph, document.createTextNode(" " + pt(opens ? "manage.pm.opens" : "manage.pm.signsOnly")));
    main.append(name, badge);
    li.append(main);
    if (!opens) li.append(...fixButton(id, name.textContent, "devices", pmStatus));
    ul.append(li);
  }
  box.append(ul);
}

// pmStatus: how adding or fixing one of those keys went, right under them.
export function pmStatus(msg, kind) {
  $("wu-pm-status").textContent = msg || "";
  $("wu-pm-status").className = "status" + (msg && kind ? " " + kind : "");
  renderPmGroup();
}

// 🤖 onlySignsIn: a passkey of theirs that has no key to the open list. fixButton
// is its "Fix this" (homekeyfix.js), as a list of none where it couldn't work:
// only an open list can give out a key to itself. say(msg, kind) is the screen's
// own status line.
export function onlySignsIn(id) { return !!(vault && dekKey && !vault.keys[id]); }
export function fixButton(id, name, from, say) {
  if (!onlySignsIn(id) || !window.PublicKeyCredential) return [];
  return [h("button", {
    type: "button", class: "pill", "aria-label": lt("keyfix.button.label", { name }),
    onclick: () => import("/static/homekeyfix.js").then((m) => m.open(id, from)).catch(() => say(lt("out.loadFailed"), "error")),
  }, lt("keyfix.button"))];
}
export function signsOnlyBadge() {
  return h("span", { class: "method-added wu-badge signs" }, h("span", { "aria-hidden": "true" }, "ⓘ"), " " + pt("manage.pm.signsOnly"));
}

async function startRemovePhrase() {
  armedPhraseRemove = false;
  if (unlockCount(vault && vault.keys) < 2) {
    renderPhraseGroup();
    verbs.devicesStatus("That’s the only thing that can open your spaces — add another way to unlock before removing it.", "error");
    return;
  }
  const p = verbs.freshProof();
  if (p) { doRemovePhrase(p); return; }
  await ensureAnchorsForConfirm();
  verbs.hideVault();
  $("devices").classList.add("hidden");
  setPendingIntent({ kind: "remove-phrase", from: "devices" });
  verbs.openMethodsConfirmStep();
}

// doRemovePhrase drops the wrap and retires the phrase in one server step,
// re-read and re-applied on a save race; never removes the last way to
// open the spaces (the devices rule).
export async function doRemovePhrase(proof) {
  verbs.devicesStatus("Removing…", "busy");
  try {
    for (let attempt = 0; attempt < 3; attempt++) {
      const got = await fetchBlob(state.token);
      if (!got) throw userError("Couldn’t remove it.");
      const o = await openBlob(got.bytes, dekKey);
      const next = withoutPhrase({ obj: o.obj, keys: o.keys });
      if (!Object.keys(next.keys).length) {
        throw userError("That’s the only thing that can open your spaces — add another way to unlock before removing it.");
      }
      const sealed = await sealBlob(next.obj, dekKey, next.keys);
      // Always the server: the vault header can't say whether the phrase
      // still signs in — only home knows, and only its remove retires it.
      try {
        const { version } = await phraseRemove({ token: state.token, proof, blob: sealed, ifMatch: got.version }, phraseDeps);
        setVault({ obj: next.obj, keys: next.keys, version });
      } catch (e) {
        if (e && e.code === "vault-changed") continue;
        if (e && e.code === "last-method") {
          throw userError("That’s the last way into your account — add another way to sign in before removing it.");
        }
        if (!(e && e.code === "no-phrase")) throw e;
        // Already gone at home: just make sure no wrap is left behind.
        if (hasPhraseEntry(o.keys)) {
          const v = await putBlob(state.token, sealed, got.version);
          if (v === null) continue;
          setVault({ obj: next.obj, keys: next.keys, version: v });
        } else {
          setVault({ obj: o.obj, keys: o.keys, version: got.version });
        }
      }
      setAnchors(null);
      await ensureAnchorsFresh();
      verbs.renderDevices();
      verbs.devicesStatus("Removed.", "ok");
      $("devices-title").focus();
      return;
    }
    throw userError("Couldn’t remove it.");
  } catch (e) {
    if (e && e.removed) return;
    verbs.renderDevices();
    verbs.devicesStatus((e && e.userMessage) || "Couldn’t remove it.", "error");
  }
  $("devices-title").focus();
}

// leavePasskeyStep: the add-a-key step's way out, back where it came from.
export function leavePasskeyStep() {
  if (passkeyFlavour === "unlock") {
    setPasskeyFlavour("signin");
    for (const sc of METHOD_SCREENS) $(sc).classList.add("hidden");
    verbs.openDevices();
    return;
  }
  verbs.backToMethodsList("", "", { reload: false });
}

// ---- reset + setters for the rest of home.js ----------------------------------
// reset is sign-out's hook (these lines were sign-out's own, moved verbatim):
// no phrase lingers in the page, and the sealed card forgets what it offered.
export function reset() {
  resetPhraseStep();
  if (phraseEntry) phraseEntry.reset(); // no phrase lingers in the page
  pendingAccountTag = "";
  pmAnchors = null;
  sealedInfo = NOTHING_READ;
  try { sessionStorage.removeItem(TRIED_KEY); } catch { /* nothing kept */ }
  armedPhraseRemove = false;
}
// The devices screen and the Sign-in options intents arm the removal and
// pick where the make card returns to.
export function setArmedPhraseRemove(v) { armedPhraseRemove = v; }
export function setPhraseMakeFrom(v) { phraseMakeFrom = v; }

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  // 🤖 Phrase sign-in's wiring (the phrase section above).
  $("unlock-nudge-make").addEventListener("click", () => startPhrase("make", "vault"));
  $("signout-guard-phrase").addEventListener("click", () => {
    $("signout-guard").classList.add("hidden");
    startPhrase("make", "vault");
  });
  $("phrase-covered-go").addEventListener("click", () => { $("phrase-covered").classList.add("hidden"); verbs.openDevices(); });
  $("phrase-covered-ok").addEventListener("click", () => { $("phrase-covered").classList.add("hidden"); $("account-menu-btn").focus(); });
  $("wu-phrase-go").addEventListener("click", () =>
    startPhrase(accountHasPhrase() ? "replace" : "add", "devices"));
  $("otherways-phrase").addEventListener("click", openPhraseStep);
  $("phrase-back").addEventListener("click", closePhraseStep);
  $("sealed-phrase-cancel").addEventListener("click", closeSealedPhrase);
  $("methods-confirm-phrase").addEventListener("click", openConfirmPhrase);
  $("phrase-make-back").addEventListener("click", () => closePhraseMake(false));
  $("noprf-make").addEventListener("click", () => {
    const from = passkeyFlavour === "unlock" ? "devices" : "methods";
    setPasskeyFlavour("signin");
    startPhrase("make", from);
  });
  $("noprf-later").addEventListener("click", leavePasskeyStep);
}
