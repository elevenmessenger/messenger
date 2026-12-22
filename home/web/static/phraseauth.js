// 🤖 Phrase sign-in — the calls to home (phrase.go). Each ceremony is two
// round trips: begin mints a 32-byte challenge for one purpose, and the
// phrase's Ed25519 key signs it (phrase.js binds the purpose and this home's
// host into the signed bytes). The server gets the lookup id, the PUBLIC key
// and signatures — never the phrase, the signing key or the KEK — and
// nothing here keeps any of them.
//
// No DOM: Node runs it (home/test/phraseauth.test.mjs) with deps =
// { fetch, rpId }; the defaults are the browser's fetch and this page's host.
//
// Failures come back as an Error with a machine `code` the UI maps to the
// signed-off copy — server text is never shown raw for these:
//   not-matched    wrong or unknown phrase (one answer for both, on purpose)
//   rate-limited   429
//   confirm        the ceremony proof lapsed — confirm it's you again
//   vault-changed  409 version conflict: another device saved first
//   phrase-taken   409: the lookup id is another account's (bug or attack)
//   last-method    409: removing it would leave no way into the account
//   no-phrase      404: there's no phrase to remove (already gone)
//   failed         anything else
// A removed-browser answer (sessionreuse.js checkRemoved) passes through
// untouched, so the caller's "this browser was removed" path still runs.

import { PHRASE_VERSION, phrasePublicKey, signPhraseChallenge } from "./phrase.js";
import { bytesToB64url } from "./crypto.js";

function resolve(deps = {}) {
  return {
    fetch: deps.fetch || globalThis.fetch.bind(globalThis),
    rpId: deps.rpId ?? globalThis.location.hostname,
  };
}

export function phraseError(code, status, cause) {
  const e = new Error("phrase request failed: " + code, cause ? { cause } : undefined);
  e.code = code;
  e.phraseCode = true;
  if (status) e.status = status;
  return e;
}

async function call(fetchFn, path, { body, token, proof } = {}) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers.Authorization = "Bearer " + token;
  if (proof) headers["X-Ceremony-Proof"] = proof;
  let res;
  try {
    res = await fetchFn(path, { method: "POST", headers, body: JSON.stringify(body || {}) });
  } catch (e) {
    if (e && e.removed) throw e;
    throw phraseError("failed", 0, e);
  }
  if (res.ok) return res.json();
  const text = (await res.text().catch(() => "")).trim();
  if (res.status === 429) throw phraseError("rate-limited", 429);
  if (res.status === 401 && /didn.t match/i.test(text)) throw phraseError("not-matched", 401);
  if (res.status === 401 && /confirm/i.test(text)) throw phraseError("confirm", 401);
  if (res.status === 409 && /version conflict/i.test(text)) throw phraseError("vault-changed", 409);
  if (res.status === 409 && /already in use/i.test(text)) throw phraseError("phrase-taken", 409);
  if (res.status === 409 && /last way/i.test(text)) throw phraseError("last-method", 409);
  if (res.status === 404) throw phraseError("no-phrase", 404);
  const e = phraseError("failed", res.status);
  e.serverText = text;
  throw e;
}

async function begin(api, purpose) {
  return call(api.fetch, "/api/phrase/begin", { body: { purpose } });
}

// phraseLogin signs in with a derived phrase: { token, proof } — exactly what
// every other door answers, so the caller lands it the same way. The signing
// seed is zeroed once used (success or not): derive afresh for another call.
export async function phraseLogin(derived, deps) {
  const api = resolve(deps);
  try {
    const b = await begin(api, "login");
    const sig = await signPhraseChallenge(derived.authSeed, "login", b.challenge, api.rpId);
    const fin = await call(api.fetch, "/api/phrase/login?session=" + encodeURIComponent(b.session),
      { body: { lookup_id: derived.lookupId, sig } });
    return { token: fin.token, proof: fin.proof };
  } finally {
    derived.authSeed.fill(0);
  }
}

// phraseRegister makes the phrase this account's (replacing any earlier
// one) in the same step as the vault write that carries its wrap: `blob`
// is the re-sealed envelope (Uint8Array), `ifMatch` the version it replaces.
// Needs this tab's link token AND a fresh ceremony proof (adding a way in).
// Answers { version } — the vault's new version.
// The register body's signature + public key are computed once, up front,
// so a save-race retry (the caller's loop) can sign again with the SAME
// derived phrase: registerer() hands back a function that only needs the
// next blob, and zeroes the seed when told it's done.
export async function phraseRegisterer(derived, deps) {
  const api = resolve(deps);
  const pubkey = await phrasePublicKey(derived.authSeed);
  return {
    // 🤖 fresh: the blob is a new list, and home holds the old one (startfresh.go).
    async register({ token, proof, blob, ifMatch, fresh = false }) {
      const b = await begin(api, "register");
      const sig = await signPhraseChallenge(derived.authSeed, "register", b.challenge, api.rpId);
      const fin = await call(api.fetch, "/api/phrase/" + (fresh ? "fresh" : "register") + "?session=" + encodeURIComponent(b.session), {
        token, proof,
        body: {
          lookup_id: derived.lookupId,
          pubkey,
          sig,
          version: PHRASE_VERSION,
          blob: bytesToB64url(blob),
          if_match: String(ifMatch),
        },
      });
      return { version: String(fin.version) };
    },
    done() { derived.authSeed.fill(0); },
  };
}

// phraseRegister: one attempt, seed zeroed after.
export async function phraseRegister(derived, opts, deps) {
  const r = await phraseRegisterer(derived, deps);
  try {
    return await r.register(opts);
  } finally {
    r.done();
  }
}

// phraseRemove retires the account's phrase with the vault write that drops
// its wrap. Same gate as registering.
export async function phraseRemove({ token, proof, blob, ifMatch }, deps) {
  const api = resolve(deps);
  const fin = await call(api.fetch, "/api/phrase/remove", {
    token, proof, body: { blob: bytesToB64url(blob), if_match: String(ifMatch) },
  });
  return { version: String(fin.version) };
}
