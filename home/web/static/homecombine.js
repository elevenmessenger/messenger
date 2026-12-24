// 🤖 homecombine.js: combine your accounts (#1098's merge) on the home page,
// split out of home.js (docs/home-modules.md, slice 7): when an added method
// already belongs to another account, prove that account, bring its vault
// over, and merge the two (merge.go). Nothing destructive happens before the
// explicit beats; cancel just drops the in-flight context.
//
// Eager: home.js's Apple and OIDC returns resume a combine in flight.
import { kekFromPRF, openBlob, unpackBlob, unwrapDEK, wrapDEK } from "/static/crypto.js";
import { ensureDevice, unlockWithDevice } from "/static/devicekey.js";
import { apiJSON, fetchBlob, runLogin } from "/static/backup-core.js";
import { friendlyCeremonyError } from "/static/ceremony-errors.js";
import { mergeRemoved } from "/static/serverlist.js";
import { keyed, placed } from "/static/savedmerge.js";
import { withHeldFrom } from "/static/lockedout.js";
import {
  combine, dekKey, device, loginBegin, OIDC_WEB, setCombine, setDevice, setPendingIntent,
  setProvisioned, state, vault,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import {
  backToMethodsList, freshProof, openMethodsConfirmStep, PROOF_MARGIN_MS, PROOF_TTL_MS,
  resetMethodsSteps, showMethodsScreen,
} from "/static/homemethods.js";

const $ = (id) => document.getElementById(id);

// ---- combine your accounts (#1098's merge) --------------------------------------

// The in-flight combine context, memory-only: which anchor kind collided
// ("email" | "apple"), the typed address (email kind), and — once stage A
// proves the other side — the ABSORBED account's credentials. Those are
// deliberately never adopted as the session and never persisted: this tab
// stays signed into the SURVIVOR; the absorbed token+proof exist only to
// move its vault and feed absorb_proof to POST /api/account/merge
// (merge.go). Cancel anywhere just drops this object — nothing destructive
// happens before the explicit beats.
// (combine lives in homestate.js: { kind, email?, absorbedToken?, absorbedProof?, absorbedExpires?, absorbedBlob?, absorbedPasskeyIds?, absorbedHeldAt? })

export function combineStatus(msg, kind) {
  const el = $("combine-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// showCombineOffer grows the offer under whichever status line carries the
// 409 — the node moves beside it (like #newhere follows its surface) and
// resets hide it again.
export function showCombineOffer(statusId) {
  $(statusId).insertAdjacentElement("afterend", $("combine-offer"));
  $("combine-offer").classList.remove("hidden");
}

// absorbedProofFresh mirrors freshProof for the OTHER side's proof — the
// merge and the absorbed-blob delete both refuse a stale one server-side,
// so a lapsed proof re-runs the prove stage instead of burning a call.
function absorbedProofFresh() {
  return !!(combine && combine.absorbedProof && combine.absorbedExpires - PROOF_MARGIN_MS > Date.now());
}

// openCombineStep is the serial combine screen. Stage A (prove the other
// account) when the absorbed side is still unproven; a proven side goes
// straight to stage B (its spaces). The Apple prove is a full round trip
// (merge-apple intent), so its return re-enters here already proven.
export function openCombineStep() {
  if (!combine) { backToMethodsList("", "", { reload: false }); return; }
  resetMethodsSteps();
  showMethodsScreen("methods-combine");
  $("combine-title").focus();
  if (absorbedProofFresh()) { combineVaultStage(); return; }
  combine.absorbedProof = ""; // a stale proof re-proves from scratch
  $("combine-prove").classList.remove("hidden");
  if (combine.kind === "email") {
    // The add-flow's code was spent by the 409 (the redeem happens before
    // the conflict answer), so a FRESH code proves the other side — say so.
    $("combine-prove-note").textContent =
      "First, prove the other account is yours: we’re sending another code to " + combine.email + ".";
    $("combine-code").classList.remove("hidden");
    combineRequestCode();
    $("combine-code-input").focus();
  } else if (combine.kind === "apple") {
    // The button says it all (Paul: no "First, prove…" preamble); only the
    // email prove keeps its note — it names where the code went.
    $("combine-prove-note").textContent = "";
    $("combine-apple-go").classList.remove("hidden");
    $("combine-apple-go").focus();
  } else {
    // A provider kind (google/microsoft/github): one generic go button,
    // dressed per provider — brand class, display name, cloned glyph.
    const p = OIDC_WEB[combine.kind];
    $("combine-prove-note").textContent = "";
    const go = $("combine-oidc-go");
    go.className = { google: "google-btn", microsoft: "ms-btn", github: "gh-btn" }[combine.kind];
    go.textContent = "Continue with " + p.display;
    const glyph = kindGlyph(combine.kind);
    if (glyph) go.prepend(glyph);
    go.focus();
  }
}

export async function combineRequestCode() {
  combineStatus("Sending a code…", "busy");
  try {
    await apiJSON("/api/email/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email: combine.email }),
    });
    combineStatus("We sent another code to prove that account is yours — check your email.", "");
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t send the code — try again.", "error");
  }
}

// The prove-by-code verify runs in SIGN-IN mode (link:false): the answer is
// the absorbed account's token + proof, held in memory only (see combine).
export async function combineCodeVerify(e) {
  e.preventDefault();
  const code = $("combine-code-input").value.trim();
  const btn = $("combine-code-verify");
  btn.disabled = true;
  btn.classList.add("loading");
  combineStatus("Checking your code…", "busy");
  const spinFloor = new Promise((r) => setTimeout(r, 900)); // same floor as the door
  try {
    const [res] = await Promise.all([apiJSON("/api/email/verify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email: combine.email, code }),
    }), spinFloor]);
    combine.absorbedToken = res.token;
    combine.absorbedProof = res.proof;
    combine.absorbedExpires = Date.now() + PROOF_TTL_MS;
    combineStatus("");
    combineVaultStage();
  } catch (err) {
    combineStatus((err && err.message) || "That code didn’t work — try again.", "error");
  } finally {
    btn.disabled = false;
    btn.classList.remove("loading");
  }
}

// The prove-by-Apple leg: a full round trip carrying the merge-apple intent;
// finishSiwaMergeProve picks the return up and re-enters the step proven.
export function combineAppleProve(e) {
  verbs.startAppleSignIn(e, { intent: "merge-apple" });
}

// kindGlyph clones a kind's brand mark from its all-ways button — one
// source per glyph (static, in-code SVG), sized for inline button use.
export function kindGlyph(kind) {
  const src = $("otherways-" + (kind === "siwa" ? "apple" : kind));
  const svg = src && src.querySelector("svg");
  if (!svg) return null;
  const c = svg.cloneNode(true);
  c.classList.remove("pk-ico");
  c.classList.add("btn-ico");
  return c;
}

// Stage B: the absorbed account's saved spaces. Nothing to move (no blob)
// skips straight to the merge; a real blob offers the honest choices —
// unlock with ITS passkey and bring them over, or (behind an inline
// are-you-sure) combine without them, destroying its sealed list.
export async function combineVaultStage() {
  $("combine-prove").classList.add("hidden");
  $("combine-code").classList.add("hidden");
  $("combine-apple-go").classList.add("hidden");
  $("combine-oidc-go").classList.add("hidden");
  $("combine-skip-confirm").classList.add("hidden");
  combineStatus("Checking the other account’s spaces…", "busy");
  let got;
  try {
    const auth = { headers: { Authorization: "Bearer " + combine.absorbedToken } };
    const { held } = await apiJSON("/api/blob/held", auth);
    combine.absorbedHeldAt = Math.max(0, ...(held || []).map((x) => x.held_at || 0));
    got = await fetchBlob(combine.absorbedToken);
    if (got) {
      const r = await apiJSON("/api/anchors", auth);
      combine.absorbedPasskeyIds = (r.anchors || []).filter((x) => x.kind === "passkey").map((x) => x.id);
    } else {
      await noteHeld();
    }
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t reach the other account — try again.", "error");
    return;
  }
  if (!got) { combineFinish(0); return; } // (a) nothing to move
  combine.absorbedBlob = got;
  combineStatus("");
  // This browser may already open the other account's list — it was signed
  // in to it before, and its device key holds a wrap there. Then no passkey
  // is needed at all, which is the usual case now passkeys are optional.
  setDevice(device || await ensureDevice());
  combine.absorbedDeviceDek = device ? await unlockWithDevice(unpackBlob(got.bytes).keys, device) : null;
  const canDevice = !!combine.absorbedDeviceDek;
  const canCeremony = !!window.PublicKeyCredential && combine.absorbedPasskeyIds.length > 0;
  // The union needs the SURVIVOR side open too: its DEK in hand and at least
  // one wrapped copy of it to seal under (a keys-less PUT would mint a blob
  // nobody could ever open).
  const canUnion = !!dekKey && !!vault && Object.keys(vault.keys || {}).length > 0;
  $("combine-vault").classList.remove("hidden");
  $("combine-unlock").classList.toggle("hidden", !((canDevice || canCeremony) && canUnion));
  $("combine-unlock").textContent = canDevice ? "Bring its spaces over" : "Unlock its spaces with its passkey";
  $("combine-skip").classList.remove("hidden");
  const note = $("combine-vault-note");
  if (canDevice && canUnion) {
    note.textContent = "The other account has saved spaces, and this browser can open them. They’ll move over with everything else.";
    $("combine-unlock").focus();
  } else if (canCeremony && canUnion) {
    note.textContent = "The other account has saved spaces. Unlock them with that account’s passkey and they’ll move over with everything else.";
    $("combine-unlock").focus();
    verbs.prefetchLogin(); // the unlock ceremony wants gesture-fresh options
  } else if (!canUnion) {
    note.textContent = "The other account has saved spaces, but your own spaces are locked right now, so they can’t be brought over. Go back and unlock your spaces with your passkey first — or combine without its spaces.";
    $("combine-skip").focus();
  } else {
    // Never steer toward the destructive skip: the list isn't lost, it's just
    // locked to that account's own devices. Say how to bring it, and leave
    // focus on the way back.
    note.textContent = "The other account has saved spaces, but nothing on this browser can open them. To bring them over, add a passkey to that account on a device where its spaces open, then combine again. Or combine without them.";
    $("combine-back").focus();
  }
}

// 🤖 noteHeld: the other account started fresh, and home is still holding its old
// list. The merge hands that list to this account; this says so in the list that
// stays, or nothing would look for it and home would delete it after its 30 days
// (lockedout.js withHeldFrom). Before anything is deleted, so a save that fails
// stops the combine. A list that's locked here can't be written, as with the rest
// of that account's spaces.
async function noteHeld() {
  if (!combine.absorbedHeldAt || !dekKey || !vault || !Object.keys(vault.keys || {}).length) return;
  vault.obj = withHeldFrom(vault.obj, combine.absorbedHeldAt);
  await verbs.saveVault();
}

// combineUnlock runs the ABSORBED account's passkey ceremony, decrypts its
// vault, unions it into the survivor's (survivor wins ties, tombstones from
// either side hold, exactly saveVault's race rules), re-encrypts under the
// survivor's DEK, deletes the absorbed blob, then merges.
export async function combineUnlock() {
  const btn = $("combine-unlock");
  btn.disabled = true;
  if (combine.absorbedDeviceDek) { await combineAbsorb(combine.absorbedDeviceDek, null); return; }
  combineStatus("Confirm with the OTHER account’s passkey…", "busy");
  let fin;
  try {
    fin = await runLogin(loginBegin);
  } catch (e) {
    combineStatus(friendlyCeremonyError(e, "signin").message, "error");
    verbs.prefetchLogin();
    btn.disabled = false;
    return;
  }
  verbs.prefetchLogin(); // options were spent either way
  // The ceremony MUST land on the absorbed account — its credential ids are
  // exactly the passkey ids its anchors listing gave us. A miss means the
  // wrong passkey was picked (likely this account's own): explain and retry.
  if (!combine.absorbedPasskeyIds.includes(fin.credId)) {
    combineStatus("That passkey opens a different account — choose the OTHER account’s passkey and try again.", "error");
    btn.disabled = false;
    return;
  }
  // Freshest absorbed credentials win (the ceremony just minted a proof).
  combine.absorbedToken = fin.token;
  combine.absorbedProof = fin.proof;
  combine.absorbedExpires = Date.now() + PROOF_TTL_MS;
  try {
    if (!fin.prf) throw new Error("That passkey can’t unlock spaces in this browser — try it on another device, or combine without its spaces.");
    const kek = await kekFromPRF(fin.prf);
    const wrapped = unpackBlob(combine.absorbedBlob.bytes).keys[fin.credId];
    if (!wrapped) throw new Error("That passkey can’t unlock the other account’s spaces.");
    const absDek = await unwrapDEK(wrapped, kek);
    await combineAbsorb(absDek, { credId: fin.credId, kek });
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t bring its spaces over.", "error");
    btn.disabled = false;
  }
}

// combineAbsorb opens the absorbed list with its DEK (from this browser's
// key, or the absorbed passkey's ceremony), unions it into the survivor's,
// and finishes the merge. passkey, when the DEK came from one, also gets a
// wrap of the SURVIVOR's DEK so that passkey opens the combined list.
async function combineAbsorb(absDek, passkey) {
  const btn = $("combine-unlock");
  try {
    const opened = await openBlob(combine.absorbedBlob.bytes, absDek);
    combineStatus("Bringing its spaces over…", "busy");
    // Union under saveVault's rules: absorbed first, survivor overlays
    // (survivor wins ties by url); tombstones from either side hold unless
    // the SURVIVOR's live list still carries the entry.
    const before = (vault.obj.servers || []).length;
    const merged = new Map((opened.obj.servers || []).map((sv) => [sv.url, sv]));
    // 🤖 …except that an entry with no key never replaces one that has it.
    for (const sv of vault.obj.servers || []) merged.set(sv.url, placed(keyed(sv, merged.get(sv.url)), sv));
    const removed = mergeRemoved(opened.obj.removed, vault.obj.removed)
      .filter((t) => !(vault.obj.servers || []).some((sv) => sv.url === t.url));
    vault.obj.servers = [...merged.values()].filter((sv) => !removed.some((t) => t.url === sv.url));
    if (removed.length) vault.obj.removed = removed; else delete vault.obj.removed;
    // Method labels ride the union too: absorbed first, survivor overlays —
    // the moved-over anchors keep the names their old account gave them.
    const labels = { ...(opened.obj.methods || {}), ...(vault.obj.methods || {}) };
    if (Object.keys(labels).length) vault.obj.methods = labels;
    const movedSpaces = vault.obj.servers.length - before;
    vault.obj = withHeldFrom(vault.obj, combine.absorbedHeldAt); // 🤖 noteHeld, in the same save
    // The absorbed passkey just proved AND unlocked — after the merge it
    // signs into the survivor, so wrap the survivor's DEK for it too: it
    // should OPEN the combined list, not hit the sealed prompt.
    if (passkey) vault.keys[passkey.credId] = await wrapDEK(dekKey, passkey.kek);
    await verbs.saveVault(); // CAS PUT of the survivor's union, retrying once
    await deleteAbsorbedBlob(); // client-first ordering: emptied before merge
    combineFinish(movedSpaces);
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t bring its spaces over.", "error");
    btn.disabled = false;
  }
}

// The skip path's inline are-you-sure: destroying the absorbed account's
// sealed spaces list must be an explicit, plainly-worded beat of its own.
export function combineSkip() {
  $("combine-unlock").classList.add("hidden");
  $("combine-skip").classList.add("hidden");
  $("combine-skip-confirm").classList.remove("hidden");
  $("combine-skip-yes").focus();
}

export async function combineSkipYes() {
  const btn = $("combine-skip-yes");
  btn.disabled = true;
  combineStatus("Clearing its spaces list…", "busy");
  try {
    await noteHeld();
    await deleteAbsorbedBlob();
    combineFinish(0);
  } catch (e) {
    combineStatus((e && e.message) || "Couldn’t clear the other account’s spaces list.", "error");
  } finally {
    btn.disabled = false;
  }
}

// deleteAbsorbedBlob is the ceremony-gated DELETE /api/blob, authed by the
// ABSORBED side's proof — merge.go's precondition (client-first ordering).
async function deleteAbsorbedBlob() {
  if (!absorbedProofFresh()) {
    openCombineStep(); // stale other-side proof: prove again, then retry
    combineStatus("That took a while — prove the other account again first.", "error");
    throw new Error("prove the other account again first");
  }
  const res = await fetch("/api/blob", { method: "DELETE", headers: { "X-Ceremony-Proof": combine.absorbedProof } });
  if (!res.ok && res.status !== 404) {
    throw new Error(((await res.text().catch(() => "")) || "").trim() || "Couldn’t clear the other account’s spaces list.");
  }
}

// Stage C: the merge itself — both sides' fresh proofs (merge.go's
// both-sides-proofs auth), then the plain-words outcome back on the list.
export async function combineFinish(movedSpaces = 0) {
  if (!combine) { backToMethodsList("", "", { reload: false }); return; }
  const sp = freshProof();
  if (!sp) {
    // The SURVIVOR's proof lapsed mid-combine: the confirm step runs, then
    // finishes right here (memory-only intent — a confirm-with-Apple trip
    // would lose the combine context, and intentToken serializes this to
    // nothing on purpose).
    setPendingIntent({ kind: "combine-finish", movedSpaces });
    openMethodsConfirmStep("That took a while — confirm it’s you again to finish combining.");
    return;
  }
  if (!absorbedProofFresh()) {
    openCombineStep();
    combineStatus("That took a while — prove the other account again first.", "error");
    return;
  }
  showMethodsScreen("methods-combine");
  combineStatus("Combining the accounts…", "busy");
  let res;
  try {
    res = await fetch("/api/account/merge", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + state.token,
        "X-Ceremony-Proof": sp,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ absorb_proof: combine.absorbedProof }),
    });
  } catch {
    combineStatus("Couldn’t reach the server — try again.", "error");
    return;
  }
  if (!res.ok) {
    // The server's plain refusals verbatim (same-account, still-holds-a-
    // backup, a stale proof), landed on this step for another go.
    combineStatus(((await res.text().catch(() => "")) || "").trim() || "Couldn’t combine the accounts.", "error");
    return;
  }
  const body = await res.json().catch(() => ({}));
  const movedMethods = (body.moved && (body.moved.anchors || 0) + (body.moved.passkeys || 0)) || 0;
  let msg = "Accounts combined — " + movedMethods.toLocaleString() + " sign-in method" +
    (movedMethods === 1 ? "" : "s") + " moved";
  if (movedSpaces > 0) {
    msg += ", " + movedSpaces.toLocaleString() + " space" + (movedSpaces === 1 ? "" : "s") + " brought over";
  }
  msg += ".";
  const held = combine.absorbedHeldAt > 0;
  setCombine(null);
  // 🤖 The old lists are this account's now, so this browser can look at once.
  if (held) import("/static/homeheld.js").then((m) => m.withThisBrowser()).catch(() => { /* next visit */ });
  backToMethodsList(msg, "ok"); // reloads the anchors — the moved methods appear
  if (movedSpaces > 0 && vault) setProvisioned(null); // the ledger may know the new spaces
}

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  $("combine-oidc-go").addEventListener("click", (e) => {
    if (combine && OIDC_WEB[combine.kind]) verbs.startOidcSignIn(combine.kind, e, { intent: "merge-" + combine.kind, select: true });
  });
  // The combine step (#1098's merge): offer → prove → its spaces → the merge.
  $("combine-offer-go").addEventListener("click", openCombineStep);
  $("combine-back").addEventListener("click", () => {
    setCombine(null); // cancel leaves both accounts untouched
    backToMethodsList("", "", { reload: false });
  });
  $("combine-code-form").addEventListener("submit", combineCodeVerify);
  $("combine-resend").addEventListener("click", combineRequestCode);
  $("combine-apple-go").addEventListener("click", combineAppleProve);
  $("combine-unlock").addEventListener("click", combineUnlock);
  $("combine-skip").addEventListener("click", combineSkip);
  $("combine-skip-yes").addEventListener("click", combineSkipYes);
  $("combine-skip-no").addEventListener("click", combineVaultStage);
}
