// The join page (see docs/threads-and-dms.md). An invite link is /join/<label>#<T>
// (optionally #<T>~<name> for an add-device link). The fragment is never sent to
// the server. Joining sets up the user's keypair — generated fresh for a new
// person, or unwrapped from the link for an added device — registers the public
// key in the roster, claims a device token, and stores the session.
import { decrypt, generateUserKeypair, deriveInvite, wrapThreadKey } from "/static/crypto.js";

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
    let payload;
    try {
      payload = await decrypt(wrapKey, info.wrapped);
    } catch {
      return showError("Couldn't unlock this link (wrong or corrupt secret).");
    }
    if (payload.priv) {
      // Add-device link: it carries this user's keypair (and name) — just sign in.
      showStatus("Signing you in…");
      return finish(id, fragName || "Me", payload.pub, payload.priv);
    }
    if (payload.threadKey) {
      // User invite: it drops the joiner into a DM with the person who invited them.
      // In the native embed the shell owns identities (Keychain) — never adopt a
      // stray webview session; always run the fresh-person flow and hand back.
      const existing = window.__lchatEmbed ? null : loadSession();
      if (existing && existing.token && existing.userPub && existing.userPriv) {
        // Already a member on this device → join that DM as your existing self.
        showStatus("Opening your chat…");
        return adoptExisting(id, payload.threadKey, existing);
      }
      // New person: pick a screen name (pre-filled with the inviter's suggestion),
      // generate a keypair, join into the DM.
      return showForm(fragName || info.label, async (name) => {
        showStatus("Setting up…");
        const kp = await generateUserKeypair();
        const wrappedSelf = await wrapThreadKey(payload.threadKey, kp.publicKey);
        finish(id, name, kp.publicKey, kp.privateKey, wrappedSelf);
      });
    }
    // Unknown payload shape — fall through and treat as a fresh join.
  }

  // New person: pick a screen name (pre-filled if the inviter suggested one), then
  // generate a fresh keypair. In the native embed the shell owns identities (and a
  // confirm() would freeze the webview) — skip the replace warning there.
  const existing = window.__lchatEmbed ? null : loadSession();
  if (existing && existing.token && !confirmReplace(existing)) return location.replace("/");
  showForm(fragName || info.label, async (name) => {
    showStatus("Setting up…");
    const kp = await generateUserKeypair();
    finish(id, name, kp.publicKey, kp.privateKey);
  });
}

async function finish(id, name, pub, priv, wrappedSelf = "") {
  let claim;
  try {
    claim = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/claim`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ label: name, wrapped: wrappedSelf }),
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
  if (!window.__lchatEmbed) {
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token: claim.token, name, userPub: pub, userPriv: priv }));
    // Land straight in the DM this invite created (the app opens it on boot).
    if (claim.thread_id) localStorage.setItem("lchat_open_thread", claim.thread_id);
  }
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

// adoptExisting joins the invite's pending DM as the member already signed in on
// this device (rather than creating a new person). We wrap the DM key to our
// existing public key and let the server swap us in for the placeholder.
async function adoptExisting(id, threadKeyB64, existing) {
  try {
    const wrapped = await wrapThreadKey(threadKeyB64, existing.userPub);
    const r = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/adopt`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: existing.token, wrapped }),
      })
    ).json();
    if (!r.ok) {
      return showError("This invite has been used or is no longer valid. Ask for a new one.");
    }
    if (r.thread_id) localStorage.setItem("lchat_open_thread", r.thread_id);
    location.href = "/";
  } catch {
    showError("Couldn't reach the server. Try again.");
  }
}

// Who is already signed in here? The app keeps sessions in a multi-server
// registry keyed by origin (the legacy single-session key is only a hand-off
// slot that the app consumes on boot), so check the registry first.
function loadSession() {
  try {
    const list = JSON.parse(localStorage.getItem("lchat_servers") || "[]");
    if (Array.isArray(list)) {
      const rec = list.find((s) => s && s.origin === location.origin && s.token);
      if (rec) return rec;
    }
  } catch {}
  try {
    return JSON.parse(localStorage.getItem(SESSION_KEY) || "null");
  } catch {
    return null;
  }
}

// One identity per server per browser: a fresh join overwrites this origin's
// record, and the replaced identity's private key has no server-side copy —
// never do that silently.
function confirmReplace(existing) {
  return confirm(
    `This browser is already signed in here as “${existing.name || "someone"}”. ` +
      `Joining as a new person will replace that identity on this device — its chats ` +
      `will become unreadable here unless it's signed in on another device or backed up. Continue?`
  );
}

// ---- views --------------------------------------------------------------

function showForm(defaultName, onSubmit) {
  card.classList.remove("onboard", "status");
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
  card.classList.add("status"); // centers the spinner + message in the card
  card.innerHTML = "";
  const spinner = document.createElement("div");
  spinner.className = "status-spinner";
  const p = document.createElement("p");
  p.className = "status-msg";
  p.textContent = msg;
  card.appendChild(spinner);
  card.appendChild(p);
}

function showError(msg) {
  card.classList.remove("onboard", "status");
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
