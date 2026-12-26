// 🤖 sealedbranding.js: the space's name, description, photo and contact, in the
// clear or sealed (docs/no-plaintext.md). Sealed, they're one blob the server
// can't read, opened with the branding key B: from an invite link, or from the
// copy kept under the space's key.
//
// Any admin can change them, seal them or unseal them, from anywhere. So nothing
// here trusts what was read earlier: every change starts from a fresh read, and
// says which blob it started from, which the server refuses if it's no longer
// the one it has (branding.go). A refused change starts again from what's there.
import { b64urlToBytes, bytesToB64url, decrypt, decryptBytes, deriveBrandingKey, encrypt, encryptBytes, importKey, mintBrandingKey, unwrapThreadKey } from "/static/crypto.js";
import { adminAuth } from "/static/peoplebridge.js";
import { brandingB, instanceKey, instanceKeyB64, session, setBrandingB } from "/static/shellstate.js";

const KEPT = "lchat_branding_b"; // this browser's copy of B
const TRIES = 4;

// now is what's in force, as far as this page knows:
//   { g, sealed: false }                        g: what /api/group said
//   { g, sealed: true, blob, salt }             sealed, and it can't be opened here
//   { …, b, key, branding }                     and opened
let now = { g: {}, sealed: false };
let turn = 0, newest = 0; // so a slow read can't undo what a later one found
let named = () => {};

// onBrandingName: what to do with a name that was just saved.
export const onBrandingName = (f) => { named = f; };
export const brandingSealed = () => now.sealed;

function take(s, mine) {
  if (mine < newest) return;
  newest = mine;
  now = s;
  if (s.sealed && !s.branding) return setBrandingB(null); // none that's any use in a link
  setBrandingB(s.b || null);
  try {
    if (s.b) localStorage.setItem(KEPT, s.b);
    else localStorage.removeItem(KEPT);
  } catch {}
}

async function open(g) {
  if (!g.sealed) return { g, sealed: false };
  const s = { g, sealed: true, blob: g.branding_blob || "", salt: g.branding_salt || "" };
  const opening = async (b) => {
    if (!b) return null;
    try {
      const key = now.key && now.b === b && now.salt === s.salt ? now.key : await deriveBrandingKey(b, s.salt);
      return { ...s, b, key, branding: await decrypt(key, s.blob) };
    } catch {
      return null; // another B: unsealing and sealing again makes a new one
    }
  };
  let kept = "";
  try { kept = localStorage.getItem(KEPT); } catch {}
  const copy = async () => {
    try { return (await decrypt(instanceKey, g.branding_key_sealed)).b; } catch { return ""; }
  };
  return (await opening(brandingB)) || (kept !== brandingB && (await opening(kept))) || (await opening(await copy())) || s;
}

// readBranding asks the space, and goes by its answer from then on. Throws when
// it couldn't ask.
export async function readBranding() {
  const mine = ++turn;
  const r = await fetch(`/api/group?token=${encodeURIComponent(session.token)}`);
  if (!r.ok) throw new Error("group: " + r.status);
  const s = await open(await r.json());
  take(s, mine);
  return s;
}

// spaceKey is the space's key as it is now: { key, b64 }, or null when this
// person hasn't got it. The one this page has may be from before an admin
// started with a new one, and a copy locked with that is no use to anybody.
export async function spaceKey() {
  // A page inside today's apps is given the key, and has nothing to open one with.
  if (!session.userPriv) return instanceKey && { key: instanceKey, b64: instanceKeyB64 };
  const r = await fetch(`/api/instance-key?token=${encodeURIComponent(session.token)}`);
  if (!r.ok) throw new Error("space key: " + r.status);
  const { wrapped } = await r.json();
  if (!wrapped) return null;
  const b64 = await unwrapThreadKey(wrapped, session.userPriv);
  return { key: await importKey(b64), b64 };
}

const post = (path, body) => fetch(path, { method: "POST", headers: adminAuth(), body: JSON.stringify(body) });
const answer = (r) => (r.ok ? "ok" : r.status === 409 ? "again" : r.status === 400 ? "invalid" : "error");

// changing runs a change on what's there now, again if somebody else's got in
// first: "ok", "invalid" or "error".
async function changing(change) {
  try {
    for (let n = 0; n < TRIES; n++) {
      const r = await change(await readBranding());
      if (r !== "again") return r;
    }
  } catch {}
  return "error";
}

async function reseal(s, patch, photo) {
  const space = s.branding && (await spaceKey());
  if (!space) return "error";
  // The server can't see inside, so its rule for a name is kept here.
  if (patch.name !== undefined && (!patch.name.trim() || [...patch.name].length > 60)) return "invalid";
  const branding = { ...s.branding, ...patch }, blob = await encrypt(s.key, branding);
  const r = answer(await post("/api/admin/branding/seal", {
    branding_was: s.blob,
    branding_blob: blob,
    branding_salt: s.salt,
    branding_key_sealed: await encrypt(space.key, { b: s.b }),
    ...(photo && { avatar_sealed: bytesToB64url(await encryptBytes(s.key, photo)) }),
  }));
  if (r === "ok") {
    take({ ...s, blob, branding }, ++turn);
    if (branding.name) named(branding.name);
  }
  return r;
}

// saveBranding changes some of { name, description, admin_name, admin_email,
// avatar_alt }, and leaves the rest as it is.
export const saveBranding = (patch) => changing(async (s) => {
  if (s.sealed) return reseal(s, patch);
  const { description, avatar_alt, ...three } = patch;
  let r = "ok";
  if (Object.keys(three).length) {
    // This one empties what it isn't sent.
    const { name = "", admin_name = "", admin_email = "" } = s.g;
    r = answer(await post("/api/admin/group", { name, admin_name, admin_email, ...three }));
    if (r === "ok" && three.name) named(three.name);
  }
  if (r === "ok" && description !== undefined) r = answer(await post("/api/group-description", { description }));
  if (r === "ok" && avatar_alt !== undefined) r = answer(await post("/api/admin/settings", { avatar_alt }));
  return r;
});

// saveBrandingPhoto: a new photo (a JPEG) and its description, or whether it worked.
export const saveBrandingPhoto = async (bytes, alt = "") => (await changing(async (s) => {
  if (s.sealed) return reseal(s, { avatar_mime: "image/jpeg", avatar_alt: alt }, bytes);
  return answer(await fetch("/api/admin/server-avatar?alt=" + encodeURIComponent(alt), {
    method: "POST",
    headers: { Authorization: "Bearer " + session.token },
    body: bytes,
  }));
})) === "ok";

export async function removeBrandingPhoto() {
  try {
    if (!(await fetch("/api/admin/server-avatar", { method: "DELETE", headers: adminAuth() })).ok) return false;
  } catch {
    return false;
  }
  // The server empties its description; a sealed one is ours to empty.
  await changing(async (s) => (s.branding?.avatar_alt ? reseal(s, { avatar_alt: "" }) : "ok"));
  return true;
}

// brandingPhotoURL: something an <img> can show, or null when it can't be opened.
// The caller has checked there is a photo.
export async function brandingPhotoURL(s) {
  s ||= await readBranding().catch(() => now);
  if (!s.sealed) return "/api/server-avatar?t=" + Date.now();
  if (!s.branding) return null;
  try {
    // Not the browser's copy, which is kept a minute and may be from before
    // the photo was sealed or changed.
    const r = await fetch("/api/server-avatar", { cache: "no-store" });
    if (!r.ok) return null;
    const photo = await decryptBytes(s.key, b64urlToBytes(await r.text()));
    return URL.createObjectURL(new Blob([photo], { type: s.branding.avatar_mime || "image/jpeg" }));
  } catch {
    return null;
  }
}

// sealBranding makes a new B and locks what's there under it. The server clears
// everything readable in the same request.
export const sealBranding = () => changing(async (s) => {
  if (s.sealed) return "ok"; // somebody else just did
  const space = await spaceKey();
  if (!space) return "error";
  const { g } = s, b = mintBrandingKey(), salt = bytesToB64url(crypto.getRandomValues(new Uint8Array(16))), key = await deriveBrandingKey(b, salt);
  const branding = { name: g.name || "", description: g.description || "", admin_name: g.admin_name || "", admin_email: g.admin_email || "", avatar_alt: g.avatar_alt || "", avatar_mime: "" };
  const body = { branding_was: "", branding_salt: salt, branding_key_sealed: await encrypt(space.key, { b }) };
  if (g.avatar) {
    // The server drops a readable photo it gets no sealed one for, so without
    // this one nothing is written.
    const r = await fetch("/api/server-avatar", { cache: "no-store" });
    if (!r.ok) return "error";
    branding.avatar_mime = r.headers.get("Content-Type") || "image/jpeg";
    body.avatar_sealed = bytesToB64url(await encryptBytes(key, new Uint8Array(await r.arrayBuffer())));
  }
  body.branding_blob = await encrypt(key, branding);
  const r = answer(await post("/api/admin/branding/seal", body));
  if (r === "ok") take({ g, sealed: true, blob: body.branding_blob, salt, b, key, branding }, ++turn);
  return r;
});

// unsealBranding hands the server the words it can't read for itself. A sealed
// photo is no use to it, and is dropped: the admin adds it again.
export const unsealBranding = () => changing(async (s) => {
  if (!s.sealed) return "ok"; // somebody else just did
  if (!s.branding) return "error";
  const { name = "", description = "", admin_name = "", admin_email = "", avatar_alt = "" } = s.branding;
  const r = answer(await post("/api/admin/branding/unseal", { branding_was: s.blob, name, description, admin_name, admin_email, avatar_alt }));
  if (r === "ok") take({ g: { ...s.g, sealed: false }, sealed: false }, ++turn);
  return r;
});
