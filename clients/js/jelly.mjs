// 🤖 Jelly API-consumer client for Node 18+ — web/static/crypto.js's ECIES
// core adapted to Node's WebCrypto (no dependencies), plus a thin fetch
// wrapper over the JSON API. The server stores every content field sealed to
// the team's public key and serves only ciphertext — it cannot decrypt what
// it stores — so an API consumer holds the team private key (delivered
// out-of-band with its bearer token) and opens blobs locally.
//
// Wire format (pinned cross-language by test/interop/seal-vector.json):
// base64url( ephPub(65, uncompressed P-256) || iv(12) || AES-256-GCM ct+tag ),
// key = HKDF-SHA256(ECDH x-coordinate, empty salt, info "jelly-seal", 32).

import { pathToFileURL } from "node:url";

const subtle = globalThis.crypto.subtle;
const EC = { name: "ECDH", namedCurve: "P-256" };
const SEAL_INFO = "jelly-seal"; // must match crypto.go's sealInfo

// Node's base64 decoder accepts both alphabets and optional padding, so keys
// copied through padding-happy tools still work.
export function b64urlToBytes(s) {
  return new Uint8Array(Buffer.from(s, "base64"));
}

export function bytesToB64url(bytes) {
  return Buffer.from(bytes).toString("base64url");
}

// deriveBits yields the shared point's X coordinate — the same bytes Go's
// crypto/ecdh feeds HKDF — so every implementation derives the same AES key.
async function eciesKey(privKey, pubKey) {
  const bits = await subtle.deriveBits({ name: "ECDH", public: pubKey }, privKey, 256);
  const ikm = await subtle.importKey("raw", bits, "HKDF", false, ["deriveKey"]);
  return subtle.deriveKey(
    { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: new TextEncoder().encode(SEAL_INFO) },
    ikm, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"],
  );
}

// openSealed opens one sealed blob with the team private key (PKCS#8 DER,
// base64url — the form keys travel in) and returns the plaintext bytes.
// (The browser's crypto.js names its JSON-parsing variant openSealed; here
// the bytes/JSON split is explicit so raw payloads stay reachable.)
export async function openSealed(privKeyB64, sealedB64) {
  const buf = b64urlToBytes(sealedB64);
  if (buf.length < 65 + 12 + 16) throw new Error("sealed blob too short");
  const ephPub = await subtle.importKey("raw", buf.slice(0, 65), EC, false, []);
  const priv = await subtle.importKey("pkcs8", b64urlToBytes(privKeyB64), EC, false, ["deriveBits"]);
  const aes = await eciesKey(priv, ephPub);
  const pt = await subtle.decrypt({ name: "AES-GCM", iv: buf.slice(65, 77) }, aes, buf.slice(77));
  return new Uint8Array(pt);
}

// openSealedJSON parses the plaintext as JSON — the shape every content
// column stores.
export async function openSealedJSON(privKeyB64, sealedB64) {
  return JSON.parse(new TextDecoder().decode(await openSealed(privKeyB64, sealedB64)));
}

// seal seals bytes (or a string, UTF-8 encoded) to the team public key (raw
// 65-byte point, base64url). Needed to POST comments and drafts, which must
// reach the server already opaque.
export async function seal(teamPubB64, plaintext) {
  if (typeof plaintext === "string") plaintext = new TextEncoder().encode(plaintext);
  const pub = await subtle.importKey("raw", b64urlToBytes(teamPubB64), EC, false, []);
  const eph = await subtle.generateKey(EC, true, ["deriveBits"]);
  const aes = await eciesKey(eph.privateKey, pub);
  const iv = globalThis.crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await subtle.encrypt({ name: "AES-GCM", iv }, aes, plaintext));
  const ephPub = new Uint8Array(await subtle.exportKey("raw", eph.publicKey));
  const out = new Uint8Array(ephPub.length + iv.length + ct.length);
  out.set(ephPub, 0);
  out.set(iv, ephPub.length);
  out.set(ct, ephPub.length + iv.length);
  return bytesToB64url(out);
}

export async function sealJSON(teamPubB64, value) {
  return seal(teamPubB64, JSON.stringify(value));
}

// JellyClient is the thin API wrapper. The bearer token authenticates; the
// team private key decrypts; the key is never sent anywhere.
export class JellyClient {
  constructor(baseURL, token, teamPrivateKey) {
    this.baseURL = baseURL.replace(/\/+$/, "");
    this.token = token;
    this.privateKey = teamPrivateKey;
  }

  async #get(path) {
    const resp = await fetch(this.baseURL + path, { headers: { Authorization: `Bearer ${this.token}` } });
    if (!resp.ok) throw new Error(`GET ${path}: ${resp.status} ${(await resp.text()).trim()}`);
    return resp.json();
  }

  // Decrypt failures become null — a consumer with the wrong key sees
  // structure, never garbage, matching the web client's behaviour.
  async #open(sealed, field) {
    if (!sealed) return null;
    try {
      const v = await openSealedJSON(this.privateKey, sealed);
      return field ? (v?.[field] ?? null) : v;
    } catch {
      return null;
    }
  }

  // boot — team identity (including the sealing public key), roster,
  // mailboxes, labels. Nothing in it needs the private key.
  boot() {
    return this.#get("/api/boot");
  }

  // conversations lists a view ("inbox", "all", "archived", "spam", "trash",
  // "snoozed", "sent"), decrypting subject, preview and contact name into
  // plain fields beside their *_sealed originals.
  async conversations(view = "inbox") {
    const { conversations } = await this.#get(`/api/conversations?view=${encodeURIComponent(view)}`);
    for (const c of conversations) {
      c.subject = await this.#open(c.subject_sealed, "subject");
      c.preview = await this.#open(c.preview_sealed, "text");
      if (c.contact) c.contact.name = await this.#open(c.contact.name_sealed, "name");
    }
    return conversations;
  }

  // conversation fetches one conversation with its timeline decrypted:
  // conversation.subject, each message's and internal note's payload under
  // "body", and contact names.
  async conversation(id) {
    const data = await this.#get(`/api/conversations/${id}`);
    data.conversation.subject = await this.#open(data.conversation.subject_sealed, "subject");
    for (const m of data.messages ?? []) m.body = await this.#open(m.sealed);
    for (const c of data.comments ?? []) c.body = await this.#open(c.sealed);
    for (const ct of Object.values(data.contacts ?? {})) ct.name = await this.#open(ct.name_sealed, "name");
    return data;
  }
}

// Tiny CLI so clients/test.sh can cross-check seals between languages:
//   node jelly.mjs seal <pub>              stdin plaintext → stdout sealed
//   node jelly.mjs open <privPkcs8> <sealed>   plaintext → stdout
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [cmd, key, blob] = process.argv.slice(2);
  if (cmd === "seal" && key) {
    const chunks = [];
    for await (const chunk of process.stdin) chunks.push(chunk);
    process.stdout.write(await seal(key, new Uint8Array(Buffer.concat(chunks))) + "\n");
  } else if (cmd === "open" && key && blob) {
    process.stdout.write(await openSealed(key, blob));
  } else {
    process.stderr.write("usage: jelly.mjs seal <pub> | open <privPkcs8> <sealed>\n");
    process.exit(2);
  }
}
