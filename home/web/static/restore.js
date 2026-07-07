// The restore page. A signed-out instance (e.g. chat.paulca.com) navigates here
// (same tab) to sign back in from the user's passkey-protected backup. Passkeys
// are bound to THIS origin, so the instance can't run the ceremony — it hands us
// { ret, nonce, ephPub } in the URL fragment (ret = which instance, ephPub = an
// ephemeral public key it just generated). We unlock the blob with the passkey,
// find that instance's entry, ECIES-wrap its credentials to ephPub (so they're
// never plaintext in the return URL), and redirect back to the instance with the
// wrapped blob + nonce. The instance verifies the nonce and unwraps with the
// ephemeral private key it kept locally.
//
// We return ONLY the entry matching ret — never the whole list. A page that
// sends us a ret we don't have in the backup gets nothing back.

import {
  b64urlToBytes, bytesToB64url, kekFromPRF, unwrapDEK, unpackBlob, openBlob, wrapToPublicKey,
} from "/static/crypto.js";
import { beginLogin, runLogin, fetchBlob } from "/static/backup-core.js";

const $ = (id) => document.getElementById(id);
function setStatus(msg, kind) {
  const el = $("status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

function readPayload() {
  const raw = location.hash.slice(1);
  if (!raw) return null;
  try {
    const p = JSON.parse(new TextDecoder().decode(b64urlToBytes(raw)));
    if (!p || typeof p.ret !== "string" || typeof p.nonce !== "string" || typeof p.ephPub !== "string") return null;
    new URL(p.ret); // must parse — it's the redirect target
    return p;
  } catch {
    return null;
  }
}

const payload = readPayload();
// Drop the fragment from the address bar as soon as we've read it.
try { history.replaceState(null, "", location.pathname); } catch {}

const retOrigin = payload ? new URL(payload.ret).origin : null;

// Ceremony options are pre-fetched (Safari activation — see the enrol page).
let loginBegin = null;
function prefetch() {
  return beginLogin().then((v) => { loginBegin = v; }).catch(() => { loginBegin = null; });
}

async function restore() {
  $("restore").disabled = true;
  setStatus("Waiting for your passkey…", "busy");
  const { token, credId, prf } = await runLogin(loginBegin);
  if (!prf) {
    setStatus("Signed in, but this browser didn't return a PRF result, so the backup can't be unlocked here.", "error");
    $("restore").disabled = false;
    return;
  }
  const got = await fetchBlob(token);
  if (!got) {
    setStatus("No backup found for this passkey.", "error");
    $("restore").disabled = false;
    return;
  }
  const kek = await kekFromPRF(prf);
  const { keys } = unpackBlob(got.bytes);
  const wrapped = keys[credId];
  if (!wrapped) {
    setStatus("This passkey isn't one of the backup's keys.", "error");
    $("restore").disabled = false;
    return;
  }
  const dek = await unwrapDEK(wrapped, kek);
  const { obj } = await openBlob(got.bytes, dek);

  // Only the entry whose origin matches the requester (ret) is ever returned.
  const host = new URL(payload.ret).host;
  const entry = (obj.servers || []).find((s) => {
    try { return new URL(s.url).origin === retOrigin; } catch { return false; }
  });
  if (!entry || !entry.credentials) {
    setStatus(`Your backup doesn't include ${host}. Open the chat from an invite instead.`, "error");
    $("restore").disabled = false;
    return;
  }

  // Wrap the credentials to the instance's ephemeral public key — ciphertext in
  // the return URL, decryptable only by the ephemeral private key it kept.
  const credsB64 = bytesToB64url(new TextEncoder().encode(JSON.stringify(entry.credentials)));
  const sealed = await wrapToPublicKey(credsB64, payload.ephPub);
  const back = JSON.stringify({ nonce: payload.nonce, wrapped: sealed });
  const frag = "#lchat_restore=" + encodeURIComponent(bytesToB64url(new TextEncoder().encode(back)));
  setStatus("Unlocked. Taking you back to your chat…", "ok");
  $("actions").classList.add("hidden");
  // Seal the tile's key badge (→ green check) and hold a short beat before
  // leaving, so success is legible instead of a flash before the redirect.
  $("badge").classList.add("sealed");
  setTimeout(() => location.replace(retOrigin + "/" + frag), 600);
}

const onError = (err) => {
  if (err && err.name === "NotAllowedError") {
    setStatus("Passkey prompt was cancelled or blocked. If you didn't cancel, try again.", "error");
  } else {
    setStatus((err && err.message) || String(err), "error");
  }
  // Reveal the retry button — the auto-run keeps it hidden until it's needed
  // (a cancelled sheet, or a browser that refuses a no-gesture ceremony).
  $("actions").classList.remove("hidden");
  $("restore").disabled = false;
  prefetch(); // spent options — refresh for a retry
};

// ---- boot ---------------------------------------------------------------------

if (!payload) {
  setStatus("This page was opened without a valid request. Go back to your chat and choose “Restore with a passkey”.", "error");
  $("actions").classList.add("hidden");
  $("entry").classList.add("hidden"); // no entry to show — a placeholder tile would mislead
} else if (!window.PublicKeyCredential) {
  // The payload is valid, so the tile can still name the chat under the error.
  $("entry-host").textContent = new URL(payload.ret).host;
  setStatus("This browser doesn't support passkeys.", "error");
  $("actions").classList.add("hidden");
} else {
  $("entry-host").textContent = new URL(payload.ret).host;
  $("restore").addEventListener("click", () => restore().catch(onError));
  // The user already clicked "Sign in" on the instance — run the ceremony
  // immediately; this page is a loading screen. If the browser refuses a
  // no-gesture ceremony (Safari can, as NotAllowedError) or the sheet is
  // cancelled, onError reveals the button so one tap retries with real
  // user activation.
  prefetch().then(() => restore()).catch(onError);
}
