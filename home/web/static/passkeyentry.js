// 🤖 passkeyentry.js: giving a passkey its own key to the saved list. Pure rules
// over injected reads and writes, so they run under Node
// (home/test/passkeyentry.test.mjs). When to try is homepasskeyentry.js.
//
// The list's header has one entry per way to open it, named by what opens it. A
// passkey with no entry signs someone in and then leaves them locked out of
// their own spaces. The entry can only be made while the list is open (it wraps
// the list's key) by a passkey that was just used (it is wrapped under a key
// that only the passkey can derive).
//
// What this never does:
//   - replace an entry. One that this passkey can't open may still be right for
//     another browser: some password managers derive differently in each place.
//   - touch the list itself or anyone else's entry. Only the header is rewritten
//     (rekeyEnvelope), and only over the version it was read from.
//   - add an entry for a passkey that is no longer on the account.
import { openBlob, rekeyEnvelope, unpackBlob, wrapDEK } from "./crypto.js";

// addPasskeyEntry returns what happened:
//   { result: "added" | "there", wrap }   the list has an entry for credId
//   { result: "gone" }      the passkey isn't on this account
//   { result: "unsaved" }   there is no saved list yet
//   { result: "otherKey" }  this tab's key doesn't open the saved list any more
//   { result: "left" }      wanted() said no: signed out while this ran
// and throws when home can't be reached, or the list kept changing underneath.
//
//   kek, dek        the passkey's derived key, and the open list's key
//   fetchBlob()     { bytes, version } or null; putBlob(bytes, version) the new
//                   version, or null when someone else saved first
//   passkeys()      the ids on the account now, asked of home every time
//   removeEntry()   takes the entry out again
export async function addPasskeyEntry({ credId, kek, dek, fetchBlob, putBlob, passkeys, removeEntry, wanted = () => true }) {
  for (let attempt = 0; attempt < 3; attempt++) {
    const got = await fetchBlob();
    if (!got) return { result: "unsaved" };
    const { keys } = unpackBlob(got.bytes);
    if (Object.hasOwn(keys, credId)) return { result: "there", wrap: keys[credId] };
    // Someone started fresh elsewhere: wrapping the old key would leave an entry
    // that opens nothing, and that nothing here may replace.
    try { await openBlob(got.bytes, dek); } catch { return { result: "otherKey" }; }
    if (!(await passkeys()).includes(credId)) return { result: "gone" };
    const wrap = await wrapDEK(dek, kek);
    if (!wanted()) return { result: "left" };
    if (await putBlob(rekeyEnvelope(got.bytes, { ...keys, [credId]: wrap }), got.version) === null) continue;
    // Taken off the account between the look and the save: that removal found no
    // entry to drop, so drop it here.
    if (!(await passkeys().catch(() => [credId])).includes(credId)) {
      await removeEntry();
      return { result: "gone" };
    }
    return { result: "added", wrap };
  }
  throw new Error("could not save after retry");
}
