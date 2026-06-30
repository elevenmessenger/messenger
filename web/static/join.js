// Handles invite links. Shapes (see docs/invite-redesign.md):
//   legacy: /join/<token>#k=<key>          — key carried in the fragment
//   new:    /join/<label>#<T>              — T (in the fragment) unwraps a
//                                            server-stored, server-blind key
//   device: /join/<label>#<T>~<name>       — same, plus your name, so adding
//                                            your own device skips the prompt
// The fragment is never sent to the server in any case.
import { importKey, deriveInvite, unwrapGroupKey, randomSecret, wrapGroupKey } from "/static/crypto.js";
import { needsHomeScreen } from "/static/push.js";

const SESSION_KEY = "lchat_session";
const card = document.getElementById("card");

const isStandalone =
  window.matchMedia("(display-mode: standalone)").matches || window.navigator.standalone === true;

const seg = decodeURIComponent(location.pathname.split("/").filter(Boolean).pop() || "");
const params = new URLSearchParams(location.hash.slice(1));
const legacyKey = params.get("k");
// New-style fragment: "<T>" or "<T>~<encoded name>" ("~" can't appear in T).
const rawFrag = legacyKey ? "" : location.hash.slice(1);
const tilde = rawFrag.indexOf("~");
const T = tilde < 0 ? rawFrag : rawFrag.slice(0, tilde);
const fragName = tilde < 0 ? "" : safeDecode(rawFrag.slice(tilde + 1));

init();

function init() {
  // Already running as the installed app? The link in this URL was the one used
  // to install it (likely already spent) — don't claim it here. Send them to the
  // root, where the app signs in via paste-to-join.
  if (isStandalone) return location.replace("/");
  // Inside the native app's WKWebView: if this chat is already joined (its session
  // is in localStorage), don't re-claim the single-use invite — just show the feed.
  if (window.__lchatEmbed && hasStoredSession()) return location.replace("/");
  if (!legacyKey && !T) return showError("This link is missing its secret.");
  if (legacyKey) return initLegacy();
  return initNew();
}

function hasStoredSession() {
  try {
    const s = JSON.parse(localStorage.getItem(SESSION_KEY) || "null");
    return !!(s && s.token && s.key && s.name);
  } catch {
    return false;
  }
}

// After a successful claim: store the session, then either open the chat or — on
// iOS Safari, where notifications need a Home Screen app with its own storage —
// guide the Home Screen setup (mint a fresh link to paste inside the app).
function finishJoin(session) {
  localStorage.setItem(SESSION_KEY, JSON.stringify(session));
  // Inside the native app's WKWebView: hand the resolved session to the app so it
  // persists it (future opens skip this join screen) and go straight to the feed —
  // there's no "Add to Home Screen" step inside the app.
  if (window.__lchatEmbed) {
    try {
      window.webkit?.messageHandlers?.lchat?.postMessage({
        joined: { token: session.token, key: session.key, name: session.name },
      });
    } catch (e) {}
    return location.replace("/");
  }
  if (needsHomeScreen()) return showHomeScreenSetup(session);
  location.href = "/"; // drop the fragment from the URL bar
}

// ---- new: T unwraps a server-stored wrapped key -------------------------

async function initNew() {
  let id, wrapKey;
  try {
    ({ id, wrapKey } = await deriveInvite(T));
  } catch {
    return showError("This link's secret is malformed.");
  }
  let info;
  try {
    info = await (await fetch(`/api/key-invite/${encodeURIComponent(id)}`)).json();
  } catch {
    return showError("Couldn't reach the server. Try again.");
  }
  if (!info.ok || !info.wrapped) {
    return showError("This invite has been used or is no longer valid. Ask for a new one.");
  }
  let groupKey;
  try {
    groupKey = await unwrapGroupKey(info.wrapped, wrapKey);
    await importKey(groupKey); // sanity-check the unwrapped key
  } catch {
    return showError("Couldn't unlock this invite (wrong or corrupt secret).");
  }

  const claimAndGo = async (name) => {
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
    // token is now a device token (ongoing auth); key is the unwrapped group key.
    finishJoin({ token: claim.token, key: groupKey, name });
  };

  // A device-add link already carries your name — just join, no prompt.
  if (fragName) {
    showStatus("Signing you in…");
    return claimAndGo(fragName);
  }
  showForm(seg, claimAndGo);
}

// ---- legacy: key carried directly in the #fragment ----------------------

async function initLegacy() {
  const token = seg;
  if (!token || !legacyKey) return showError("This link is missing its secret key.");
  try {
    await importKey(legacyKey);
  } catch {
    return showError("This link's secret key is malformed.");
  }
  let info;
  try {
    info = await (await fetch(`/api/invite/${encodeURIComponent(token)}`)).json();
  } catch {
    return showError("Couldn't reach the server. Try again.");
  }
  if (!info.ok) {
    return showError(
      info.revoked
        ? "This invite has been turned off. Ask for a new one."
        : "This invite link is invalid. Ask for a new one."
    );
  }
  showForm(info.label || "", async (name) => {
    try {
      await fetch(`/api/invite/${encodeURIComponent(token)}/claim`, { method: "POST" });
    } catch {}
    finishJoin({ token, key: legacyKey, name });
  });
}

// ---- iOS Safari: set up the Home Screen app -----------------------------

// Mint a fresh single-use device link tied to this member, for them to paste
// inside the installed app. The browser wraps the key it already holds, so the
// server stays blind. Mirrors chat.js's "Add a device".
async function mintDeviceLink(session) {
  const t = randomSecret();
  const { id, wrapKey } = await deriveInvite(t);
  const wrapped = await wrapGroupKey(session.key, wrapKey);
  const res = await fetch("/api/device-invites", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, label: session.name, id, wrapped }),
  });
  if (!res.ok) throw new Error("mint failed");
  const slug =
    (session.name || "device").trim().replace(/[^\w]+/g, "-").replace(/^-+|-+$/g, "") || "device";
  return `${location.origin}/join/${encodeURIComponent(slug)}#${t}~${encodeURIComponent(session.name)}`;
}

async function showHomeScreenSetup(session) {
  showStatus("Setting up…");
  let link = "";
  try {
    link = await mintDeviceLink(session);
  } catch {
    // Couldn't mint — they can still use Safari, or "Add a device" from the app menu.
  }

  card.classList.add("onboard");
  card.innerHTML = "";
  card.appendChild(document.getElementById("homescreen-tpl").content.cloneNode(true));

  const copy = card.querySelector("#hs-copy");
  if (link) {
    copy.onclick = async () => {
      try {
        await navigator.clipboard.writeText(link);
        copy.textContent = "Link copied ✓";
        setTimeout(() => (copy.textContent = "Copy sign-in link"), 2500);
      } catch {
        copy.textContent = "Press and hold to copy, or use “Add a device” in the app";
      }
    };
  } else {
    copy.disabled = true;
    copy.textContent = "Couldn't make a link — use “Add a device” in the app";
  }

  card.querySelector("#hs-open").onclick = () => location.assign("/");
}

// ---- shared name form ---------------------------------------------------

function showForm(defaultName, onSubmit) {
  card.innerHTML = "";
  card.appendChild(document.getElementById("form-tpl").content.cloneNode(true));
  const input = card.querySelector("#name");
  if (defaultName) input.value = defaultName; // pre-fill from the invite's label
  input.focus();
  input.select();
  card.querySelector("#join-form").onsubmit = (e) => {
    e.preventDefault();
    const name = input.value.trim();
    if (name) onSubmit(name);
  };
}

function showStatus(msg) {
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
