// Handles invite links. Shapes (see docs/invite-redesign.md):
//   legacy: /join/<token>#k=<key>          — key carried in the fragment
//   new:    /join/<label>#<T>              — T (in the fragment) unwraps a
//                                            server-stored, server-blind key
//   device: /join/<label>#<T>~<name>       — same, plus your name, so adding
//                                            your own device skips the prompt
// The fragment is never sent to the server in any case.
import { importKey, deriveInvite, unwrapGroupKey } from "/static/crypto.js";
import { needsHomeScreen } from "/static/push.js";

const SESSION_KEY = "lchat_session";
const card = document.getElementById("card");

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
  if (!legacyKey && !T) return showError("This link is missing its secret.");
  // iOS Safari can't get notifications until the chat is on the Home Screen, and
  // a PWA there has its own storage — so joining here would land in Safari and
  // burn the single-use link. Guide install-then-paste instead of claiming now.
  if (needsHomeScreen()) return showInstall();
  if (legacyKey) return initLegacy();
  return initNew();
}

// iOS Safari: copy the link, add to Home Screen, then paste inside the app.
function showInstall() {
  card.classList.add("onboard");
  card.innerHTML = "";
  card.appendChild(document.getElementById("install-tpl").content.cloneNode(true));
  // iOS has no API to add to the Home Screen from a page (no beforeinstallprompt),
  // so this can only copy the link — the install itself is manual via the Share
  // sheet. Keep the label a plain copy confirmation so it doesn't look like a step.
  const copy = card.querySelector("#install-copy");
  copy.onclick = async () => {
    try {
      await navigator.clipboard.writeText(location.href);
      copy.textContent = "Link copied ✓";
      setTimeout(() => (copy.textContent = "Copy link"), 2500);
    } catch {
      copy.textContent = "Press and hold the address bar to copy the link";
    }
  };
  // Escape hatch: join right here in Safari (no notifications, spends the link).
  card.querySelector("#install-continue").onclick = () => {
    card.classList.remove("onboard");
    if (legacyKey) initLegacy();
    else initNew();
  };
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
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token: claim.token, key: groupKey, name }));
    location.href = "/"; // drop the fragment from the URL bar
  };

  // A device-add link already carries your name — just join, no prompt.
  if (fragName) {
    showStatus("Adding this device…");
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
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token, key: legacyKey, name }));
    location.href = "/";
  });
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
