// 🤖 adminlevelsbridge.js: what Admin asks the server about access levels. The
// page fetches it with its other parts, so the chats never load it.
//
// A level has a key of its own, made and handed out in the browsers of people
// who hold it (billingui.js). The server only has copies it can't open.
import { ensureTierKeys, loadTiers } from "/static/billingui.js";
import { knownPerson } from "/static/peoplebridge.js";
import { session, tiers } from "/static/shellstate.js";

// readLevels: the levels and how the space takes payments, or null.
export const readLevels = (bridge) => async () => {
  const [read, pay] = await Promise.all([loadTiers(), bridge.billingStatus()]);
  if (read === false) return null;
  const canConnect = !!pay && pay.platform && (await bridge.billingOAuthReady().catch(() => false));
  return { levels: tiers, pay: pay || {}, canConnect };
};

// setIn puts one person in a level or takes them out. One at a time: the first
// person in a new level is who its key is made for, and it's only made once.
let turn = Promise.resolve();
export function setIn(level, person, into) {
  return (turn = turn.then(async () => {
    try {
      const r = await fetch(`/api/tiers/${encodeURIComponent(level)}/${into ? "members" : "remove"}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: session.token, user_id: person }),
      });
      if (!r.ok) return false;
    } catch {
      return false;
    }
    if (!into) return true;
    await ensureTierKeys(level, (id) => knownPerson(id)?.public_key).catch(() => {}); // or somebody else who holds it gives it to them later
    return true;
  }));
}
