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
//   failed         anything else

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
    throw phraseError("failed", 0, e);
  }
  if (res.ok) return res.json();
  const text = (await res.text().catch(() => "")).trim();
  if (res.status === 429) throw phraseError("rate-limited", 429);
  if (res.status === 401 && /didn.t match/i.test(text)) throw phraseError("not-matched", 401);
  if (res.status === 401 && /confirm/i.test(text)) throw phraseError("confirm", 401);
  if (res.status === 409 && /version conflict/i.test(text)) throw phraseError("vault-changed", 409);
  if (res.status === 409 && /already in use/i.test(text)) throw phraseError("phrase-taken", 409);
  const e = phraseError("failed", res.status);
  e.serverText = text;
  throw e;
}

async function begin(api, purpose) {
  return call(api.fetch, "/api/phrase/begin", { body: { purpose } });
}

// phraseLogin signs in with a derived phrase: { token, proof } — exactly what
// every other door answers, so the caller lands it the same way.
export async function phraseLogin(derived, deps) {
  const api = resolve(deps);
  const b = await begin(api, "login");
  const sig = await signPhraseChallenge(derived.authSeed, "login", b.challenge, api.rpId);
  const fin = await call(api.fetch, "/api/phrase/login?session=" + encodeURIComponent(b.session),
    { body: { lookup_id: derived.lookupId, sig } });
  return { token: fin.token, proof: fin.proof };
}

// phraseRegister makes the phrase this account's (replacing any earlier
// one) in the same step as the vault write that carries its wrap: `blob`
// is the re-sealed envelope (Uint8Array), `ifMatch` the version it replaces.
// Needs this tab's link token AND a fresh ceremony proof (adding a way in).
// Answers { version } — the vault's new version.
export async function phraseRegister(derived, { token, proof, blob, ifMatch }, deps) {
  const api = resolve(deps);
  const b = await begin(api, "register");
  const sig = await signPhraseChallenge(derived.authSeed, "register", b.challenge, api.rpId);
  const fin = await call(api.fetch, "/api/phrase/register?session=" + encodeURIComponent(b.session), {
    token, proof,
    body: {
      lookup_id: derived.lookupId,
      pubkey: await phrasePublicKey(derived.authSeed),
      sig,
      version: PHRASE_VERSION,
      blob: bytesToB64url(blob),
      if_match: String(ifMatch),
    },
  });
  return { version: String(fin.version) };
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
