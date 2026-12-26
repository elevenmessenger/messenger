// 🤖 newspacekey.js: "Start with a new key", when names and photos won't open
// (Admin → Server). The space forgets its key, and a new one is made here and
// now. Otherwise nobody has one until a browser next opens the space, and a
// sealed name couldn't be opened by anyone who joins after that: the copy of
// its key that's kept for them is locked with the key that's gone.
// SpaceBranding.swift and AdminSpace.swift do the same.
import { encrypt } from "/static/crypto.js";
import { adminAuth } from "/static/peoplebridge.js";
import { readBranding, saveBranding, spaceKey } from "/static/sealedbranding.js";
import { instanceKey, myUserId, roster, session, setInstanceKey } from "/static/shellstate.js";
import { verbs } from "/static/shellverbs.js";

// startWithNewKey says how far it got: "made", "forgotten" when there's no new
// key yet, or "" when nothing was changed.
export async function startWithNewKey() {
  // While the old key can still open it, in case this browser hasn't its own copy.
  await readBranding().catch(() => {});
  const me = roster.find((e) => e.user_id === myUserId), name = session.name || (me && me.label) || "";
  try {
    if (!(await fetch("/api/admin/instance-key/reset", { method: "POST", headers: adminAuth() })).ok) return "";
  } catch {
    return "";
  }
  setInstanceKey(null, null);
  try {
    // Makes one and hands it to everybody here, or takes the one somebody
    // else's browser has just made. The space keeps whichever came first.
    await verbs.setupInstanceKey();
    const { key, b64 } = (await spaceKey()) || {};
    setInstanceKey(key || null, b64 || null);
    if (!key) return "forgotten";
  } catch {
    setInstanceKey(null, null);
    return "forgotten";
  }
  // The key is there now, whatever becomes of the rest.
  try {
    if (name) {
      await fetch("/api/label", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, label_blob: await encrypt(instanceKey, name) }),
      });
    }
    // The same words again, with a copy of their key under the new one. Nothing
    // is sent when the name isn't sealed, or can't be opened here.
    await saveBranding({});
    await verbs.loadRoster();
    await verbs.onInstanceKeyReady();
  } catch (e) {
    console.error("new key:", e);
  }
  return "made";
}
