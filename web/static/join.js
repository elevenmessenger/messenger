// 🤖 Two flows share this page:
//   /join/<inviteToken>#<teamPrivPkcs8> — invited member: claim the invite,
//     keep the team key from the fragment.
//   /setup#<setupToken> — first owner: generate the team keypair HERE, post
//     only the public half. The private key never leaves this browser except
//     inside future invite links' fragments.
import { saveSession } from "./api.js";
import { generateTeamKeypair } from "./crypto.js";

const form = document.getElementById("join-form");
const status = document.getElementById("join-status");
const isSetup = location.pathname === "/setup";
const inviteToken = isSetup ? null : decodeURIComponent(location.pathname.split("/").pop());
const frag = location.hash.slice(1);

if (isSetup) {
  document.getElementById("join-title").textContent = "Set up your team";
  document.getElementById("join-blurb").textContent =
    "You're the first member. Your browser will generate the team's encryption key — the server keeps only the public half.";
  document.getElementById("join-submit").textContent = "Create team";
  if (!frag) status.textContent = "This setup link is missing its token.";
} else if (!frag) {
  status.textContent = "This invite link is missing the team key — ask whoever invited you for a fresh link.";
} else {
  fetch(`/api/join/${encodeURIComponent(inviteToken)}`).then(async (r) => {
    if (!r.ok) {
      status.textContent = "This invite has already been used or was revoked.";
      form.hidden = true;
      return;
    }
    const info = await r.json();
    if (info.email) document.getElementById("join-email").value = info.email;
  });
}

form.addEventListener("submit", async (e) => {
  e.preventDefault();
  status.textContent = "";
  const name = document.getElementById("join-name").value.trim();
  const email = document.getElementById("join-email").value.trim();
  try {
    let priv, body, path;
    if (isSetup) {
      const kp = await generateTeamKeypair();
      priv = kp.privateKey;
      path = "/api/setup";
      body = { token: frag, team_pub: kp.publicKey, name, email };
    } else {
      priv = frag;
      path = "/api/join";
      body = { token: inviteToken, name, email };
    }
    const resp = await fetch(path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    if (!resp.ok) throw new Error(await resp.text());
    const { member_token } = await resp.json();
    saveSession({ token: member_token, priv, name });
    history.replaceState(null, "", "/");
    location.replace("/");
  } catch (err) {
    status.textContent = "Couldn't join: " + err.message;
  }
});
