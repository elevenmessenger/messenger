// 🤖 homekeyfix.js: "Fix this", beside a saved key that signs someone in but
// can't open their spaces (mockup 13). One use of that key, while the list is
// open here, gives it its own entry. Reached from Sign-in options and Ways to
// unlock, and goes back to whichever it was.
//
// Nothing is signed in and home isn't asked to check anything: the browser asks
// for that one key, and homepasskeyentry.js does the rest, by its own rules (an
// entry that's already there is never replaced).
//
// Lazy: homemethods.js and homephrase.js import it on the tap.
import { askPasskey } from "/static/backup-core.js";
import { b64urlToBytes } from "/static/crypto.js";
import { formatCeremonyError } from "/static/ceremony-errors.js";
import { METHOD_SCREENS } from "/static/homestate.js";
import { keySaved, passkeyUsed, saveHeldPasskeys } from "/static/homepasskeyentry.js";
import { canMakePhrase, pmStatus, startPhrase } from "/static/homephrase.js";
import { verbs } from "/static/homeverbs.js";
import { lt } from "/static/lockoutcopy.js";
import { t as pt } from "/static/phrasecopy.js";

const $ = (id) => document.getElementById(id);
const KEY = '<svg class="pk-ico" viewBox="0 0 20 20" width="17" height="17" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="6" cy="10" r="3.2"/><path d="M9.2 10H18m-3 0v3"/></svg>';

let wired = false;
let credId = "";
let from = "methods"; // or "devices"
let step = "use";     // "use" | "save" (used, not saved yet) | "phrase"

export function open(id, origin) {
  if (!wired) wire();
  credId = id;
  from = origin;
  $("devices").classList.add("hidden");
  verbs.showMethodsScreen("key-fix");
  $("key-fix-back").setAttribute("aria-label", from === "devices" ? "Back to ways to unlock" : "Back to sign-in options");
  paint("use");
  $("key-fix-title").focus();
}

function paint(next, status = "") {
  step = next;
  $("key-fix-line").textContent = step === "phrase" ? pt("noprf.notice") : lt("keyfix.line");
  $("key-fix-status").textContent = status;
  $("key-fix-status").className = "status" + (status ? " error" : "");
  const go = $("key-fix-go");
  go.innerHTML = step === "use" ? KEY : ""; // static, in this file
  go.append(step === "use" ? lt("keyfix.go") : step === "save" ? "Try again" : pt("make"));
  go.classList.toggle("hidden", step === "phrase" && !canMakePhrase());
}

const showing = (id) => credId === id && !$("key-fix").classList.contains("hidden");

async function go() {
  if (step === "phrase") { startPhrase("make", from); return; }
  const id = credId, btn = $("key-fix-go");
  btn.disabled = true;
  btn.classList.add("loading");
  try {
    let how;
    if (step === "save") { // the key has done its part: only the save is left
      await saveHeldPasskeys();
      how = keySaved(id);
    } else {
      paint("use");
      how = await passkeyUsed({ credId: id, prf: await askPasskey(b64urlToBytes(id)) });
    }
    if (!showing(id)) return; // they went back meanwhile
    if (how === "none") { paint("phrase"); $("key-fix-title").focus(); return; }
    if (how === "waiting") { paint("save", lt("keyfix.failed")); return; }
    leave(how === "saved" ? lt("keyfix.done") : ""); // "gone": taken off the account, and the list will say so
  } catch (e) {
    // Put away: nothing went wrong, and the button is still there.
    if (showing(id)) paint("use", e && e.name === "NotAllowedError" ? "" : formatCeremonyError(e, "signin"));
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
    if (showing(id) && document.activeElement === document.body) btn.focus();
  }
}

function leave(done = "") {
  credId = "";
  if (from === "devices") {
    for (const s of METHOD_SCREENS) $(s).classList.add("hidden");
    verbs.openDevices();
    pmStatus(done, "ok");
    return;
  }
  verbs.backToMethodsList(done, "ok");
}

function wire() {
  wired = true;
  for (const el of document.querySelectorAll("#key-fix [data-lc]")) el.textContent = lt(el.dataset.lc);
  $("key-fix-back").addEventListener("click", () => leave());
  $("key-fix-no").addEventListener("click", () => leave());
  $("key-fix-go").addEventListener("click", go);
}
