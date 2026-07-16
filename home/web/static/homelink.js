// Sign-in-a-new-device links (home/devicelink.go): a signed-in device wraps
// its account session under a one-time secret so a new device — one whose
// passkey no provider can reach — can sign in by pasting a link. The secret T
// rides the link's #fragment as "h1.<T>" and never reaches any server; the
// derivations mirror the messenger's invite codec (web/static/crypto.js
// deriveInvite) under home-link domains. HomeCrypto.swift (HomeLink) is the
// byte-compatible native side — home/test/homelink.test.mjs pins the shared
// vector both suites assert against.
import { b64urlToBytes, bytesToB64url, encryptBytes, decryptBytes } from "./crypto.js";

export const LINK_PREFIX = "h1.";
export const LINK_PATH = "/link";

// A fresh 128-bit link secret.
export function randomLinkSecret() {
  return bytesToB64url(crypto.getRandomValues(new Uint8Array(16)));
}

// buildLinkFragment / parseLinkFragment — the pure fragment codec.
// A link is `${homeOrigin}/link#h1.<T>`; parse accepts a whole URL, a
// fragment, or a bare secret pasted without its chrome ("" = not a link).
export function buildLinkFragment(tB64) {
  return LINK_PREFIX + tB64;
}

export function parseLinkFragment(raw) {
  let f = (raw || "").trim();
  const hash = f.indexOf("#");
  if (hash >= 0) f = f.slice(hash + 1);
  if (!f.startsWith(LINK_PREFIX)) return "";
  const t = f.slice(LINK_PREFIX.length);
  return /^[A-Za-z0-9_-]{16,64}$/.test(t) ? t : "";
}

async function hkdf(tB64, info) {
  return crypto.subtle.importKey("raw", b64urlToBytes(tB64), "HKDF", false, ["deriveBits", "deriveKey"]).then((ikm) => ({
    ikm,
    params: { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: new TextEncoder().encode(info) },
  }));
}

// sha256hex matches the server's hashToken, so a claimHash computed here
// verifies against the claimSecret presented at claim time.
async function sha256hex(str) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(str));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// deriveDeviceLink returns { id, wrapKey, claimSecret, claimHash } from the
// secret T, each domain-separated. The server keeps only id + claimHash, so
// reading its memory is enough neither to claim nor to decrypt — both need T.
export async function deriveDeviceLink(tB64) {
  const idd = await hkdf(tB64, "eleven-homelink-id");
  const idBits = await crypto.subtle.deriveBits(idd.params, idd.ikm, 256);
  const wkd = await hkdf(tB64, "eleven-homelink-wrap");
  const wrapKey = await crypto.subtle.deriveKey(
    wkd.params, wkd.ikm, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]
  );
  const cld = await hkdf(tB64, "eleven-homelink-claim");
  const claimBits = await crypto.subtle.deriveBits(cld.params, cld.ikm, 256);
  const claimSecret = bytesToB64url(new Uint8Array(claimBits));
  const claimHash = await sha256hex(claimSecret);
  return { id: bytesToB64url(new Uint8Array(idBits)), wrapKey, claimSecret, claimHash };
}

// seal/open the link payload — { v: 1, dek: <b64url raw DEK>, credId } — under
// the derived wrapKey. Small sealed JSON, not a blob: the vault itself stays
// where it is; this hands over only the key + session shape a device needs.
export async function sealLinkPayload(wrapKey, payload) {
  const bytes = new TextEncoder().encode(JSON.stringify(payload));
  return bytesToB64url(await encryptBytes(wrapKey, bytes));
}

export async function openLinkPayload(wrapKey, wrappedB64) {
  const bytes = await decryptBytes(wrapKey, b64urlToBytes(wrappedB64));
  return JSON.parse(new TextDecoder().decode(bytes));
}
