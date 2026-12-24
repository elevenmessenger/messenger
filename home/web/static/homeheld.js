// 🤖 homeheld.js: after a fresh start, the old list's spaces come back by
// themselves once something here opens it: this browser's own key, or a saved key
// that was just used. The rules: heldlist.js. Lazy: loaded only while home may
// still have an old list.
import { unwrapDEK } from "/static/crypto.js";
import { apiJSON, fetchBlob, putBlob } from "/static/backup-core.js";
import { unlockWithDevice } from "/static/devicekey.js";
import { bringBackHeld } from "/static/heldlist.js";
import { device, dekKey, state, vault } from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import { heldDue, HELD_SEEN_KEY, mergeHeld } from "/static/lockedout.js";
import { lt } from "/static/lockoutcopy.js";

// withThisBrowser: once per fresh start, whatever it finds.
export async function withThisBrowser() {
  let seen = "";
  try { seen = localStorage.getItem(HELD_SEEN_KEY) || ""; } catch { /* looks each visit */ }
  const mark = vault && dekKey && device ? heldDue(vault.obj, seen, Date.now()) : "";
  if (!mark) return;
  await bringBack((keys) => unlockWithDevice(keys, device));
  try { localStorage.setItem(HELD_SEEN_KEY, mark); } catch { /* looks again next time */ }
}

// withPasskey: kek is what the passkey derives here. It opens only a list that
// has an entry for that passkey, made with the same derived key.
export async function withPasskey(credId, kek) {
  await bringBack((keys) => (Object.hasOwn(keys, credId) ? unwrapDEK(keys[credId], kek) : null));
}

async function bringBack(unlock) {
  const token = state.token, dek = dekKey;
  const here = () => !!vault && state.token === token && dekKey === dek;
  const { held } = await apiJSON("/api/blob/held", { headers: { Authorization: "Bearer " + token } });
  const { added, back } = await bringBackHeld({
    held, unlock, dek, wanted: here,
    fetchBlob: () => fetchBlob(token),
    putBlob: (bytes, version) => putBlob(token, bytes, version),
  });
  if (!added || !here()) return;
  // Into this tab's copy too, but not the new version: a save already under way
  // sealed a list without these. Under the old version it is told to look again.
  // Only what was saved: this copy may be older than a removal made elsewhere.
  vault.obj = mergeHeld(vault.obj, { servers: back }).obj;
  verbs.showVaultIfVisible();
  verbs.vaultStatus(lt(added === 1 ? "fresh.back.one" : "fresh.back.many", { n: added.toLocaleString() }), "ok");
}
