// Headless provisioning for the dev agent — web/static/join.js run headlessly.
// Self-contained: depends only on the shared wire format (crypto.js), not on
// agent/. Mint a fresh-person invite in the admin console (the "This is an agent"
// one, so it gets a bot badge) and pass its #fragment as LCHAT_INVITE. The
// fragment never reaches the server — we derive the invite id from it, generate
// our own keypair, claim a device token, and register the public key.
import { writeFileSync } from "node:fs";
import { deriveInvite, generateUserKeypair } from "../web/static/crypto.js";
import { parseInviteFragment } from "../web/static/invite.js";
import { BASE, NAME, SESSION_PATH } from "./config.mjs";

// Accepts either the raw secret or a full link fragment ("e1.<T>~name") — we
// parse out the secret, so pasting "the part after #" from an invite link works.
export async function provision(invite, { name = NAME, path = SESSION_PATH } = {}) {
  const post = (p, body) =>
    fetch(`${BASE}${p}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    }).then((r) => r.json());

  const { T } = parseInviteFragment(invite);
  const { id, claimSecret } = await deriveInvite(T);
  const info = await (await fetch(`${BASE}/api/key-invite/${encodeURIComponent(id)}`)).json();
  if (!info.ok) throw new Error("invite is used or invalid — mint a fresh one");
  if (info.wrapped) throw new Error("that's an add-device link; use a fresh-person invite");

  const kp = await generateUserKeypair();
  const claim = await post(`/api/key-invite/${encodeURIComponent(id)}/claim`, { claim_secret: claimSecret });
  if (!claim.ok || !claim.token) throw new Error("couldn't claim the invite (it may have just been used)");
  await post("/api/pubkey", { token: claim.token, public_key: kp.publicKey });

  const session = { token: claim.token, name, userPub: kp.publicKey, userPriv: kp.privateKey };
  writeFileSync(path, JSON.stringify(session, null, 2));
  return session;
}

// CLI: `npm run provision` (LCHAT_BASE + LCHAT_INVITE in the environment).
if (import.meta.url === `file://${process.argv[1]}`) {
  if (!BASE) {
    console.error("Set LCHAT_BASE (e.g. https://test.luan.chat)");
    process.exit(1);
  }
  const T = process.env.LCHAT_INVITE;
  if (!T) {
    console.error("Set LCHAT_INVITE to the #fragment of a fresh agent invite from the admin console.");
    process.exit(1);
  }
  try {
    const s = await provision(T);
    console.log(`Provisioned "${s.name}". Session at ${SESSION_PATH}.`);
    console.log('Now start a DM with it (or add it to a private group), then run: npm start');
  } catch (e) {
    console.error(e.message);
    process.exit(1);
  }
}
