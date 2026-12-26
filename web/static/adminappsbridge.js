// 🤖 adminappsbridge.js: what Admin asks the server about bots and installed
// apps. The page fetches it with its other parts, so the chats never load it.
//
// A bot added here gets a link, as a person would, and whatever uses the link
// becomes the bot. The secret in it stays in this browser: the server only has
// what the link is checked against.
import { deriveInvite, randomSecret } from "/static/crypto.js";
import { buildInviteFragment } from "/static/invite.js";
import { adminAuth } from "/static/peoplebridge.js";

async function ask(method, path, body) {
  try {
    const r = await fetch("/api/admin/" + path, { method, headers: adminAuth(), body: body && JSON.stringify(body) });
    return r.ok ? await r.json() : null;
  } catch {
    return null;
  }
}

// ---- bots ----
const configOf = (id) => `bots/${encodeURIComponent(id)}/config`;
export const botConfig = (id) => ask("GET", configOf(id));
// models: what the space's bots last said they can use (aimodels.js).
export const models = async () => (await ask("GET", "settings"))?.ai_models || null;

// saveBot changes only what's in patch. The server takes the whole of it, and
// another admin may have changed the rest since it was read.
export async function saveBot(id, patch) {
  const now = await botConfig(id);
  return !!now && !!(await ask("POST", configOf(id), { ...now, ...patch }));
}

async function invite(body) {
  const T = randomSecret(), { id, claimHash } = await deriveInvite(T);
  const made = await ask("POST", "key-invites", { id, wrapped: "", claim_hash: claimHash, ...body });
  // The long form: it's what a bot has always been given (internal/client/invite.go).
  return made && { id: made.user_id, link: `${location.origin}/join/join#${buildInviteFragment(T)}` };
}
// Both give back { id, link }, or null.
export const addBot = (name, config) => invite({ label: name, agent: true, ...config });
export const newBotLink = (id) => invite({ user_id: id });

// ---- installed apps ----
export const installedApps = () => ask("GET", "apps");
export const installApp = async (name, source) => !!(await ask("PUT", "apps/" + encodeURIComponent(name), { source }));
export const deleteApp = async (name) => !!(await ask("DELETE", "apps/" + encodeURIComponent(name)));
