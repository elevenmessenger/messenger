// One-time provisioning: turn an admin invite into a persisted agent session.
//
// This is web/static/join.js run headlessly. Mint a fresh-person invite in the
// admin console (ideally the "This is an agent" one so it gets a bot badge),
// then pass its #fragment as LCHAT_INVITE. The fragment never reaches the
// server: we derive the invite id from it, generate our own keypair, claim a
// device token, and register the public key in the roster.
import { deriveInvite, generateUserKeypair } from "../web/static/crypto.js";
import { BASE, AGENT_NAME, SESSION_PATH, requireBase, loadSession, saveSession } from "./config.mjs";

requireBase();

if (loadSession()) {
  console.error(`Already provisioned (${SESSION_PATH}). Delete it to re-provision.`);
  process.exit(1);
}

const T = process.env.LCHAT_INVITE;
if (!T) {
  console.error("Set LCHAT_INVITE to the #fragment of a /join/... link from the admin console.");
  process.exit(1);
}

const post = (path, body) =>
  fetch(`${BASE}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  }).then((r) => r.json());

const { id } = await deriveInvite(T);
const info = await (await fetch(`${BASE}/api/key-invite/${encodeURIComponent(id)}`)).json();
if (!info.ok) {
  console.error("Invite is used or invalid — mint a fresh one in the admin console.");
  process.exit(1);
}
if (info.wrapped) {
  console.error("That's an add-device link (it carries a keypair). Use a fresh-person invite for the agent.");
  process.exit(1);
}

const kp = await generateUserKeypair();
const claim = await post(`/api/key-invite/${encodeURIComponent(id)}/claim`, { label: AGENT_NAME });
if (!claim.ok || !claim.token) {
  console.error("Couldn't claim the invite (it may have just been used).");
  process.exit(1);
}
await post("/api/pubkey", { token: claim.token, public_key: kp.publicKey });

saveSession({ token: claim.token, name: AGENT_NAME, userPub: kp.publicKey, userPriv: kp.privateKey });
console.log(`Provisioned "${AGENT_NAME}". Session written to ${SESSION_PATH}.`);
console.log("Now add the agent to a group, or start a DM with it from the app, then run: npm start");
