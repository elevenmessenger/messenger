// 🤖 homewayin.js: the sign-up step "Make sure you can always get back in"
// (mockup 09). When only this browser's key opens the saved list, it asks for
// one more: a key the password manager carries (iCloud Keychain on Apple's
// browsers), or a phrase. Skipping takes two warnings and a tick.
// wayin.js says why it exists, when it's due and why it runs here.
//
// Lazy: home.js imports it the first time the step is due.
import { kekFromPRF, wrapDEK } from "/static/crypto.js";
import { apiJSON, runRegister } from "/static/backup-core.js";
import { deviceWrapCount } from "/static/devicekey.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import { spaceName } from "/static/serverlist.js";
import {
  dekKey, livePasskeys, METHOD_SCREENS, setLivePasskeys, setPendingIntent, vault,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { lt } from "/static/lockoutcopy.js";
import { keyKeeper, OWED_KEY, readTrip, TRIP_KEY } from "/static/wayin.js";

const $ = (id) => document.getElementById(id);
const SCREENS = ["way-in", "way-noprf", "way-skip", "way-sure", "way-beat"];
const BEAT_MS = 1000; // a meaningful moment earns a beat (700 to 1200ms)

let begin = null;       // pre-fetched, proof-carrying register options
let unsaved = null;     // { id, wrap }: a key made but not yet saved to the list
let wired = false;

const say = (id, text, kind = "") => {
  $(id).textContent = text || "";
  $(id).className = "status" + (kind ? " " + kind : "");
};
const manyDevices = () => deviceWrapCount(vault.keys) > 1;
const words = (id) => lt(manyDevices() ? id + ".devices" : id, { device: "browser" });

function trip() {
  try { return readTrip(sessionStorage.getItem(TRIP_KEY), Date.now()); } catch { return null; }
}
// The space as the person's own list names it; the trip's copy came through
// a link, so it only stands in when the list has none yet.
function tripName(t) {
  const o = t && new URL(t.url).origin;
  const mine = t && (vault.obj.servers || []).find((s) => { try { return new URL(s.url).origin === o; } catch { return false; } });
  return (mine && spaceName(mine)) || (t && t.name) || "";
}

function show(id, focus) {
  for (const s of SCREENS) $(s).classList.toggle("hidden", s !== id);
  if (focus) $(focus).focus();
}

// open shows the step over whatever screen was up.
export function open() {
  if (!wired) wire();
  verbs.hideVault();
  for (const s of [...METHOD_SCREENS, "signed-out", "reassure", "vault-sealed", "devices", "phrase-make", "create"]) {
    $(s).classList.add("hidden");
  }
  verbs.setStatus("");
  const name = tripName(trip());
  $("way-joining").textContent = name ? lt("way.joining", { space: name }) : "";
  $("way-joining").classList.toggle("hidden", !name);
  $("way-sub").textContent = words("way.sub");
  const keeper = keyKeeper({ ua: navigator.userAgent || "", maxTouchPoints: navigator.maxTouchPoints || 0, webauthn: !!window.PublicKeyCredential });
  $("way-key").classList.toggle("hidden", !keeper);
  if (keeper) {
    $("way-key-t").textContent = lt("way." + keeper);
    $("way-key-s").textContent = lt("way." + keeper + ".sub");
  }
  say("way-status", "");
  show("way-in", "way-title");
  prefetch();
}

// The options are fetched ahead of the tap: Safari drops the tap's permission
// to open the sheet across a network wait. The proof makes the new key attach
// to THIS account (webauthn.go registerBegin).
function prefetch() {
  begin = null;
  const proof = verbs.freshProof();
  if (!proof) return;
  apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } })
    .then((v) => { begin = v; }).catch(() => { begin = null; });
}

async function saveKey() {
  const btn = $("way-key");
  btn.disabled = true;
  try {
    if (!unsaved) {
      const proof = verbs.freshProof();
      if (!proof) {
        // Adding a way in needs a recent sign-in: confirm, then back here.
        setPendingIntent({ kind: "way-in" });
        await verbs.ensureAnchorsFresh();
        show("");
        verbs.openMethodsConfirmStep();
        return;
      }
      say("way-status", lt("way.waiting"), "busy");
      const opts = begin || await apiJSON("/api/register/begin", { method: "POST", headers: { "X-Ceremony-Proof": proof } });
      begin = null; // single-use
      const reg = await runRegister(opts, { allowNoPrf: true });
      verbs.noteProof(reg.proof);
      if (!reg.prf) { show("way-noprf", "way-noprf-title"); return; }
      unsaved = { id: reg.credId, wrap: await wrapDEK(dekKey, await kekFromPRF(reg.prf)) };
    }
    try {
      await verbs.addKeyEntry(unsaved.id, unsaved.wrap);
    } catch {
      // The key exists; only the save didn't land. The next tap saves it,
      // without asking for a second key.
      say("way-status", lt("way.saveFailed"), "error");
      return;
    }
    if (livePasskeys) setLivePasskeys([...livePasskeys, unsaved.id]);
    unsaved = null;
    finish("beat.key");
  } catch (e) {
    prefetch();
    // Only the browser's own errors carry a phase; the rest is us or the network.
    say("way-status", e && e.phase ? formatCeremonyError(e, "create") : lt("way.saveFailed"), "error");
  } finally {
    btn.disabled = false;
  }
}

function makePhrase() {
  show("");
  verbs.startPhrase("make", "way-in");
}

// phraseOptions: the phrase card's words when it's opened from here. The last
// button says what happens next, and the beat stands in for its "Done".
export function phraseOptions() {
  const name = tripName(trip());
  return { submitLabel: name ? lt("way.join", { space: name }) : undefined, skipDone: true };
}
export function phraseSaved() { finish("beat.phrase"); }

function settle() {
  try { localStorage.removeItem(OWED_KEY); } catch { /* it asks again next time */ }
}

// leave carries on: to the space this save came from, else the list.
export function leave() {
  const t = trip();
  try { sessionStorage.removeItem(TRIP_KEY); } catch { /* it expires by itself */ }
  if (t) { location.replace(t.url); return; }
  if (wired) show("");
  verbs.showVault();
}

function finish(line) {
  settle();
  const name = tripName(trip());
  $("way-beat-saved").textContent = lt(line);
  $("way-beat-next").textContent = name ? lt("way.joining", { space: name }) : "";
  $("way-beat-next").classList.toggle("hidden", !name);
  show("way-beat", "way-beat-title");
  setTimeout(leave, BEAT_MS);
}

function wire() {
  wired = true;
  for (const el of document.querySelectorAll("[data-lc]")) el.textContent = lt(el.dataset.lc);
  $("way-key").addEventListener("click", saveKey);
  $("way-phrase").addEventListener("click", makePhrase);
  $("way-noprf-go").addEventListener("click", makePhrase);
  $("way-skip-open").addEventListener("click", () => {
    $("way-skip-warn").textContent = words("skip.warn");
    show("way-skip", "way-skip-title");
  });
  $("way-skip-add").addEventListener("click", open);
  $("way-skip-go").addEventListener("click", () => {
    $("way-sure-warn").textContent = words("sure.warn");
    $("way-sure-tick").checked = false;
    $("way-sure-go").disabled = true;
    show("way-sure", "way-sure-title");
  });
  $("way-sure-tick").addEventListener("change", () => { $("way-sure-go").disabled = !$("way-sure-tick").checked; });
  $("way-sure-add").addEventListener("click", open);
  $("way-sure-go").addEventListener("click", () => { settle(); leave(); });
}
