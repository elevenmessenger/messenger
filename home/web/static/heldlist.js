// 🤖 heldlist.js: putting an old list's spaces back on the new list, after a
// fresh start (home/startfresh.go holds the old one for 30 days). Pure rules over
// injected reads and writes, so they run under Node (home/test/heldlist.test.mjs).
// homeheld.js runs it in the page; the apps' twin is HeldList.swift.
//
// Whatever opens an old list can bring it back: this browser's own key, or a
// saved key (a passkey) used where it still works. The old list keeps the keys it
// had when it was set aside, so nobody else's key opens it.
//
// What this never does:
//   - replace the new list. The spaces are added to the newest saved copy, which
//     is saved only over the version it was read from. If someone else saved
//     first, it starts again from theirs.
//   - change a space that has its key on the new list, or bring back one removed
//     since. One with only an address there gets its key.
//   - touch the old list. Home deletes it when its 30 days are up.
import { b64urlToBytes, openBlob, sealBlob, unpackBlob } from "./crypto.js";
import { heldSpaces, mergeHeld } from "./lockedout.js";

// bringBackHeld returns { added, back }: how many spaces it saved to the new list,
// or saved a key for, and those entries. It throws when home can't be reached, the
// new list no longer opens with `dek`, or it kept changing underneath.
//
//   held            home's rows: [{ blob }], newest first
//   unlock(keys)    the key to an old list, from its keys map, or null
//   dek             the open new list's key
//   fetchBlob()     { bytes, version } or null; putBlob(bytes, version) the new
//                   version, or null when someone else saved first
//   wanted()        false once the person has signed out
export async function bringBackHeld({ held, unlock, dek, fetchBlob, putBlob, wanted = () => true }) {
  const lists = [];
  for (const h of held || []) {
    try {
      const bytes = b64urlToBytes(h.blob);
      const its = await unlock(unpackBlob(bytes).keys);
      if (its) lists.push((await openBlob(bytes, its)).obj);
    } catch { /* one that doesn't open says nothing about the others */ }
  }
  const old = heldSpaces(lists);
  if (!old.servers.length) return { added: 0, back: [] };
  for (let attempt = 0; attempt < 5; attempt++) {
    const got = await fetchBlob();
    if (!got) throw new Error("no saved list");
    const now = await openBlob(got.bytes, dek);
    const { obj, added, back } = mergeHeld(now.obj, old);
    if (!added || !wanted()) return { added: 0, back: [] };
    if (await putBlob(await sealBlob(obj, dek, now.keys), got.version) !== null) return { added, back };
  }
  throw new Error("could not save after retry");
}
