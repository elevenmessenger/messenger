// 🤖 Composer drafts: the pure half of "a half-written message survives
// a reload". A draft is the main composer's rich text (as markdown) plus the
// attachments that finished uploading — the blobs are already on the server,
// encrypted to the thread key, so only their plain metadata needs keeping.
//
// The local store (store.js) holds no plaintext, so a draft is sealed with the
// thread key before it touches IndexedDB — the same key that already guards
// the thread's messages, so a draft is exactly as private as what it will
// become. This module is just seal / open / "is it worth keeping"; the IDB
// reads and writes live in store.js and the wiring in shell.js + chat.js.
import { encrypt, decrypt } from "./crypto.js";

const DRAFT_VERSION = 1;

// Worth persisting? Whitespace alone isn't a draft (a stray space or newline
// must not resurrect an empty-looking composer after a reload).
export function draftIsEmpty(d) {
  if (!d || typeof d !== "object") return true;
  const hasText = typeof d.md === "string" && d.md.trim() !== "";
  const hasAtts = Array.isArray(d.atts) && d.atts.length > 0;
  return !hasText && !hasAtts;
}

// Seal {md, atts} to the thread key. Returns the base64url blob store.js keeps.
export function sealDraft(key, { md, atts }) {
  return encrypt(key, { v: DRAFT_VERSION, md: md || "", atts: atts || [], ts: Date.now() });
}

// Keep only attachments that could still render a chip: a plain object with a
// string id. Anything else is dropped rather than trusted — the blob came off
// disk, and a restored chip with no id would be a send-time failure.
function cleanAtts(atts) {
  if (!Array.isArray(atts)) return [];
  return atts.filter((a) => a && typeof a === "object" && !Array.isArray(a) && typeof a.id === "string" && a.id);
}

// Open a stored draft: {md, atts}, or null when it can't be trusted — wrong
// key (thread key changed, other account), garbage, an unknown version, or a
// bad shape. Never throws: a corrupt draft is simply no draft.
export async function openDraft(key, blob) {
  if (!key || typeof blob !== "string" || !blob) return null;
  let d;
  try {
    d = await decrypt(key, blob);
  } catch {
    return null;
  }
  if (!d || typeof d !== "object" || d.v !== DRAFT_VERSION || typeof d.md !== "string") return null;
  const out = { md: d.md, atts: cleanAtts(d.atts) };
  return draftIsEmpty(out) ? null : out;
}
