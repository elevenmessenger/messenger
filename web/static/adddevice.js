// Add a device — mints a key-invite for this member and shows the sign-in
// link + QR (the fragment carries the one-time secret; the server never sees
// it). Extracted verbatim from shell.js.
import { verbs } from "/static/shellverbs.js";
import { session, brandingB } from "/static/shellstate.js";
import { buildInviteFragment } from "/static/invite.js";
import { deriveInvite, randomSecret, encrypt } from "/static/crypto.js";
import { qrCanvas } from "/static/qrcode.js";
import { launchEnrol } from "/static/backup.js";

// ---- add a device -------------------------------------------------------

export async function addDevice() {
  let link;
  try {
    const T = randomSecret();
    const { id, wrapKey, claimHash } = await deriveInvite(T);
    // Ship this user's keypair (so the new device can read every thread).
    const wrapped = await encrypt(wrapKey, { pub: session.userPub, priv: session.userPriv });
    const res = await fetch("/api/device-invites", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, id, wrapped, claim_hash: claimHash }),
    });
    if (!res.ok) throw new Error("server");
    // Neutral slug; the name rides in the #fragment (never sent to the server).
    link = `${location.origin}/join/join#${buildInviteFragment(T, session.name, brandingB || "")}`;
  } catch {
    return alert("Couldn't create a device link. Try again.");
  }
  const backdrop = verbs.modal();
  const card = backdrop.querySelector(".sheet");
  const h = document.createElement("h2");
  h.textContent = "Add a device or back up";
  const note = document.createElement("p");
  note.className = "sub";
  note.textContent = "Open this on another device to sign in there — or save it somewhere safe (like a password manager) as your backup: it's the only way back in if you lose this device. It works once, and anyone who uses it signs in as you.";
  const qr = document.createElement("div");
  qr.className = "qr-wrap";
  try {
    qr.appendChild(qrCanvas(link, { scale: 6, margin: 4 }));
  } catch {
    qr.textContent = "This link is too long to show as a QR code — use the link below.";
  }
  const box = document.createElement("div");
  box.className = "key-box mono";
  box.textContent = link;
  box.onclick = () => {
    const range = document.createRange();
    range.selectNodeContents(box);
    const sel = getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  };
  const copy = document.createElement("button");
  copy.className = "secondary";
  copy.textContent = "Copy link";
  copy.onclick = async () => {
    try {
      await navigator.clipboard.writeText(link);
      copy.textContent = "Link copied ✓";
    } catch {
      copy.textContent = "Select the link above to copy";
    }
    setTimeout(() => (copy.textContent = "Copy link"), 2000);
  };
  const done = document.createElement("button");
  done.textContent = "Done";
  done.onclick = () => backdrop.remove();
  const row = document.createElement("div");
  row.className = "row";
  row.appendChild(copy);
  // A passkey backup is the one-tap alternative to saving the link: enrol (or
  // update) this instance with the home server. Only shown when a home server
  // is configured — launchEnrol is a no-op otherwise.
  if (window.__homeOrigin) {
    const backup = document.createElement("button");
    backup.className = "secondary";
    backup.textContent = "Back up";
    backup.onclick = () => {
      backdrop.remove(); // web navigates same-tab; native/PWA opens a new context
      launchEnrol(session);
    };
    row.appendChild(backup);
  }
  row.appendChild(done);
  card.appendChild(h);
  card.appendChild(note);
  card.appendChild(qr);
  card.appendChild(box);
  card.appendChild(row);
}
