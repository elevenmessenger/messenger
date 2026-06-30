// The join page (see docs/threads-and-dms.md). An invite link is /join/<label>#<T>
// (optionally #<T>~<name> for an add-device link). The fragment is never sent to
// the server. Joining sets up the user's keypair — generated fresh for a new
// person, or unwrapped from the link for an added device — registers the public
// key in the roster, claims a device token, and stores the session.
import { decrypt, generateUserKeypair, deriveInvite } from "/static/crypto.js";

const SESSION_KEY = "lchat_session";
const card = document.getElementById("card");
const isStandalone =
  window.matchMedia("(display-mode: standalone)").matches || window.navigator.standalone === true;

const frag = location.hash.slice(1);
const tilde = frag.indexOf("~");
const T = tilde < 0 ? frag : frag.slice(0, tilde);
const fragName = tilde < 0 ? "" : safeDecode(frag.slice(tilde + 1));

init();

function init() {
  // Already installed? The link in this URL is likely spent — go to the app,
  // which signs in via paste-to-join.
  if (isStandalone && !window.__lchatEmbed) return location.replace("/");
  if (!T) return showError("This link is missing its secret.");
  start();
}

async function start() {
  let id, wrapKey, info;
  try {
    ({ id, wrapKey } = await deriveInvite(T));
    info = await (await fetch(`/api/key-invite/${encodeURIComponent(id)}`)).json();
  } catch {
    return showError("Couldn't reach the server. Try again.");
  }
  if (!info.ok) {
    return showError("This invite has been used or is no longer valid. Ask for a new one.");
  }

  if (info.wrapped) {
    // Add-device link: it carries this user's keypair (and name) — just sign in.
    let kp;
    try {
      kp = await decrypt(wrapKey, info.wrapped);
    } catch {
      return showError("Couldn't unlock this link (wrong or corrupt secret).");
    }
    showStatus("Signing you in…");
    return finish(id, fragName || "Me", kp.pub, kp.priv);
  }

  // New person: pick a screen name, then generate a fresh keypair.
  showForm(fragName, async (name) => {
    showStatus("Setting up…");
    const kp = await generateUserKeypair();
    finish(id, name, kp.publicKey, kp.privateKey);
  });
}

async function finish(id, name, pub, priv) {
  let claim;
  try {
    claim = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/claim`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ label: name }),
      })
    ).json();
  } catch {
    return showError("Couldn't reach the server. Try again.");
  }
  if (!claim.ok || !claim.token) {
    return showError("This invite was just used. Ask for a new one.");
  }
  try {
    await fetch("/api/pubkey", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: claim.token, public_key: pub }),
    });
  } catch {}
  localStorage.setItem(SESSION_KEY, JSON.stringify({ token: claim.token, name, userPub: pub, userPriv: priv }));
  if (window.__lchatEmbed) {
    // Native add-instance flow: hand the resolved identity back to the shell, which
    // moves the private key into the Keychain. Don't navigate — the shell tears the
    // one-shot join webview down once it has this.
    try {
      window.webkit.messageHandlers.lchat.postMessage({
        joined: { token: claim.token, name, userPub: pub, userPriv: priv },
      });
    } catch {}
    return;
  }
  location.href = "/"; // drop the fragment from the URL bar
}

// ---- views --------------------------------------------------------------

function showForm(defaultName, onSubmit) {
  card.classList.remove("onboard");
  card.innerHTML = "";
  card.appendChild(document.getElementById("form-tpl").content.cloneNode(true));
  const input = card.querySelector("#name");
  if (defaultName) input.value = defaultName;
  input.focus();
  input.select();
  card.querySelector("#join-form").onsubmit = (e) => {
    e.preventDefault();
    const name = input.value.trim();
    if (name) onSubmit(name);
  };
}

function showStatus(msg) {
  card.classList.remove("onboard");
  card.innerHTML = "";
  const p = document.createElement("p");
  p.className = "sub";
  p.textContent = msg;
  card.appendChild(p);
}

function showError(msg) {
  card.classList.remove("onboard");
  card.innerHTML = "";
  card.appendChild(document.getElementById("error-tpl").content.cloneNode(true));
  card.querySelector("#error-msg").textContent = msg;
}

function safeDecode(s) {
  try {
    return decodeURIComponent(s);
  } catch {
    return "";
  }
}
