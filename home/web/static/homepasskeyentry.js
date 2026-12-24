// 🤖 homepasskeyentry.js: every passkey used on this page ends up able to open
// the saved list, not only to sign in. A ceremony hands its passkey to
// passkeyUsed(). If the list is open, the missing entry is added there and then;
// if it's locked, the passkey's derived key waits in this page's memory until
// something else opens the list. Quiet: no words, and nothing waits on it.
//
// After a fresh start the same key may open the list that was set aside, so it is
// tried on that too, for as long as home keeps it (homeheld.js).
//
// The derived key is never stored and never sent. It is a CryptoKey the browser
// won't export, and it goes when it's used, at sign-out, or with the page.
// The rules: passkeyentry.js.
import { apiJSON, fetchBlob, putBlob } from "/static/backup-core.js";
import { kekFromPRF, wrapDEK } from "/static/crypto.js";
import { dekKey, setLivePasskeys, state, vault } from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { heldKept } from "/static/lockedout.js";
import { addPasskeyEntry } from "/static/passkeyentry.js";

const held = new Map(); // credential id -> { kek, entry }: its derived key, and whether it's owed an entry
let last = Promise.resolve();

// passkeyUsed: a ceremony just ran. prf is null for one that can't unlock. Most
// callers don't wait. Those that say how it went get keySaved's answer. `entry`
// false: it has one already, right or wrong here, so only an old list is tried.
export async function passkeyUsed({ credId, prf, entry = true }) {
  if (!prf) return "none";
  const token = state.token;
  try {
    const kek = await kekFromPRF(prf);
    if (state.token === token) held.set(credId, { kek, entry });
  } catch { return "none"; }
  await saveHeldPasskeys();
  return keySaved(credId);
}

// keySaved: "saved" (the list has a key for it), "waiting" (not yet: the list is
// locked, or home couldn't be reached), or "gone" (it isn't on this account).
export function keySaved(credId) {
  if (vault && vault.keys[credId]) return "saved";
  return held.get(credId)?.entry ? "waiting" : "gone";
}

// saveHeldPasskeys runs whenever the list is shown, so a passkey used while it
// was locked, or a save that didn't get through, is picked up. One at a time.
export function saveHeldPasskeys() {
  if (held.size && vault && dekKey) last = last.then(saveAll).catch(() => { /* still held: the next time the list shows */ });
  return last;
}

export function forgetHeldPasskeys() { held.clear(); }

async function saveAll() {
  const token = state.token, dek = dekKey;
  const here = () => !!vault && state.token === token && dekKey === dek;
  const passkeys = async () => {
    const r = await apiJSON("/api/anchors", { headers: { Authorization: "Bearer " + token } });
    const ids = (r.anchors || []).filter((a) => a.kind === "passkey").map((a) => a.id);
    if (here()) setLivePasskeys(ids);
    return ids;
  };
  let changed = false;
  for (const [credId, { kek, entry }] of [...held]) {
    if (!here()) return;
    if (!entry) continue;
    let wrap;
    const unsaved = vault.version === "0";
    if (unsaved) {
      // Nothing is saved until the first space is (createPasskey): the entry
      // goes along in this tab for that save to write, and the key stays held
      // until it's seen in the saved list.
      if (vault.keys[credId]) continue;
      if ((await passkeys()).includes(credId)) wrap = await wrapDEK(dek, kek);
    } else {
      const r = await addPasskeyEntry({
        credId, kek, dek, passkeys, wanted: here,
        fetchBlob: () => fetchBlob(token),
        putBlob: (bytes, version) => putBlob(token, bytes, version),
        removeEntry: () => verbs.removeKeyEntry(token, credId),
      });
      if (r.result === "otherKey" || r.result === "left" || r.result === "unsaved") continue;
      wrap = r.wrap;
    }
    if (!here()) return;
    if (!wrap) held.delete(credId); // not on this account
    else if (!unsaved) held.set(credId, { kek, entry: false });
    if (!wrap || vault.keys[credId]) continue;
    // Only the keys, not the new version: a save already under way sealed the
    // old keys, and under the new version it would drop this entry. Under the
    // old one it is told to look again, and keeps it.
    vault.keys = { ...vault.keys, [credId]: wrap };
    if (vault.version === "0") verbs.stashPendingKeys();
    changed = true;
  }
  if (changed) verbs.showVaultIfVisible();
  for (const [credId, { kek, entry }] of [...held]) {
    if (!here()) return;
    if (entry) continue;
    if (heldKept(vault.obj, Date.now())) await (await import("/static/homeheld.js")).withPasskey(credId, kek);
    if (held.get(credId)?.kek === kek) held.delete(credId);
  }
}
