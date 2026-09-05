// 🤖 App Store Connect auth + REST, shared by every ASC script in this repo
// (ios/asc-testflight.mjs on release day, ios/asc-testers.mjs for the beta
// roster). Extracted so there is exactly one copy of the JWT signing — the
// fiddly part — instead of a copy per script that can drift.
//
// Auth is the App Store Connect API key the rest of the release uses:
//   LCHAT_ASC_KEY_PATH / LCHAT_ASC_KEY_ID / LCHAT_ASC_ISSUER_ID
// Optional: LCHAT_ASC_APP_ID (default: the Eleven Messenger app record).
import { createSign } from "node:crypto";
import { readFileSync } from "node:fs";

export const APP_ID = process.env.LCHAT_ASC_APP_ID || "6787060127";

export function need(name) {
  const v = process.env[name];
  if (!v) { console.error(`error: ${name} is required`); process.exit(2); }
  return v;
}

// ASC wants an ES256 JWT. Node signs ECDSA in DER; JOSE wants raw r‖s, so the
// signature is unpacked by hand — no dependency, no build step (CLAUDE.md).
function mint() {
  const keyId = need("LCHAT_ASC_KEY_ID");
  const issuer = need("LCHAT_ASC_ISSUER_ID");
  const key = readFileSync(need("LCHAT_ASC_KEY_PATH"), "utf8");
  const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const head = b64({ alg: "ES256", kid: keyId, typ: "JWT" });
  const body = b64({ iss: issuer, iat: now, exp: now + 1200, aud: "appstoreconnect-v1" });
  const signer = createSign("SHA256");
  signer.update(`${head}.${body}`);
  signer.end();
  const der = signer.sign(key);
  let i = 2;
  if (der[1] & 0x80) i = 2 + (der[1] & 0x7f);          // long-form length
  const rLen = der[i + 1];
  const r = der.subarray(i + 2, i + 2 + rLen);
  const j = i + 2 + rLen;
  const s = der.subarray(j + 2, j + 2 + der[j + 1]);
  const pad = (b) => {
    const t = b[0] === 0 ? b.subarray(1) : b;           // strip DER sign byte
    return Buffer.concat([Buffer.alloc(32 - t.length), t]);
  };
  return `${head}.${body}.${Buffer.concat([pad(r), pad(s)]).toString("base64url")}`;
}

// Tokens are good for 20 minutes and a release can wait far longer than that
// for Apple to process a build, so re-mint on a timer rather than making every
// caller remember to refresh.
let jwt = null;
let mintedAt = 0;
function token() {
  if (!jwt || Date.now() - mintedAt > 15 * 60 * 1000) { jwt = mint(); mintedAt = Date.now(); }
  return jwt;
}

export async function api(path, { method = "GET", body } = {}) {
  const res = await fetch("https://api.appstoreconnect.apple.com" + path, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  const json = text ? JSON.parse(text) : null;
  if (res.status >= 400) {
    const detail = (json?.errors || []).map((e) => `${e.title}: ${e.detail}`).join("; ");
    throw new Error(`${method} ${path} → ${res.status} ${detail || text}`);
  }
  return json;
}

// Beta groups are addressed by name everywhere in our scripts — the ids are
// opaque and the names ("Internal", "External Testers") are what an operator
// reads in App Store Connect.
export async function groupNamed(name) {
  const groups = await api(`/v1/apps/${APP_ID}/betaGroups?limit=50`);
  const g = groups.data.find((x) => x.attributes.name === name);
  if (!g) throw new Error(`no beta group named "${name}" on this app`);
  return g;
}
