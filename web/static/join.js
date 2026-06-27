// Reads the invite token from the path and the encryption key from the
// #fragment (which the browser never sends to the server), then lets the user
// pick a screen name and stashes everything locally.
import { importKey } from "/static/crypto.js";

const SESSION_KEY = "lchat_session";
const card = document.getElementById("card");

const token = location.pathname.split("/").filter(Boolean).pop();
const hash = new URLSearchParams(location.hash.slice(1));
const key = hash.get("k");

init();

async function init() {
  if (!token || !key) return showError("This link is missing its secret key.");

  // The key must be a valid AES-GCM key before we trust the link.
  try {
    await importKey(key);
  } catch {
    return showError("This link's secret key is malformed.");
  }

  let info;
  try {
    const res = await fetch(`/api/invite/${encodeURIComponent(token)}`);
    info = await res.json();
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

  showForm(info.label || "");
}

function showForm(label) {
  card.innerHTML = "";
  card.appendChild(document.getElementById("form-tpl").content.cloneNode(true));
  const input = card.querySelector("#name");
  if (label) input.value = label; // pre-fill from the invite's label
  input.focus();
  input.select();
  card.querySelector("#join-form").onsubmit = async (e) => {
    e.preventDefault();
    const name = input.value.trim();
    if (!name) return;
    try {
      await fetch(`/api/invite/${encodeURIComponent(token)}/claim`, { method: "POST" });
    } catch {}
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token, key, name }));
    // Redirect WITHOUT the fragment so the key isn't left in the URL bar.
    location.href = "/";
  };
}

function showError(msg) {
  card.innerHTML = "";
  card.appendChild(document.getElementById("error-tpl").content.cloneNode(true));
  card.querySelector("#error-msg").textContent = msg;
}
