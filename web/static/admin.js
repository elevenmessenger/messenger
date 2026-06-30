import {
  generateKey,
  importKey,
  randomSecret,
  deriveInvite,
  wrapGroupKey,
} from "/static/crypto.js";
import { qrCanvas } from "/static/qrcode.js";

const ADMIN_KEY = "lchat_admin_token";
const GROUP_KEY = "lchat_group_key";

// Admin token + chat key both ride in the #fragment so they aren't sent on page load.
const hash = new URLSearchParams(location.hash.slice(1));
const fragToken = hash.get("token");
const fragKey = hash.get("k");
if (fragToken) localStorage.setItem(ADMIN_KEY, fragToken);
if (fragToken || fragKey) history.replaceState(null, "", location.pathname); // scrub URL bar
const adminToken = localStorage.getItem(ADMIN_KEY);

const locked = document.getElementById("locked");
const keyRequired = document.getElementById("keyRequired");
const console_ = document.getElementById("console");

init();

async function init() {
  if (!adminToken) return show(locked);

  // Verify the token, and learn whether the chat already has members (legacy
  // invites or new-model users) so we don't mint a fresh, conflicting key.
  const res = await api("GET", "/api/admin/users");
  if (!res.ok) {
    localStorage.removeItem(ADMIN_KEY);
    return show(locked);
  }
  const users = (await res.json()).users || [];
  let legacyCount = 0;
  try {
    const inv = await api("GET", "/api/admin/invites");
    if (inv.ok) legacyCount = ((await inv.json()).invites || []).length;
  } catch {}
  const chatExists = users.length > 0 || legacyCount > 0;

  // Resolve the chat key before showing anything that depends on it.
  if (!(await resolveGroupKey(chatExists))) return; // key-required screen shown; await paste

  hide(locked);
  hide(keyRequired);
  show(console_);

  wireKeyControls();
  wireMasterLink();
  wireGroupName();
  wireTestPush();
  wireCreate();
  refreshKeyUI();
  renderUsers(users);
}

// ---- group key ----------------------------------------------------------

// Decide which key this browser should use, robustly avoiding accidental splits.
async function resolveGroupKey(chatExists) {
  // 1. A key in the fragment is the canonical "master link" — always adopt it.
  if (fragKey) {
    try {
      await importKey(fragKey); // validate
      localStorage.setItem(GROUP_KEY, fragKey);
      return true;
    } catch {
      // malformed fragment key — ignore and fall through to other sources
    }
  }
  // 2. A key from a previous visit on this browser.
  if (localStorage.getItem(GROUP_KEY)) return true;
  // 3. No key anywhere: only mint one for a brand-new chat (no members yet).
  if (!chatExists) {
    const { b64 } = await generateKey();
    localStorage.setItem(GROUP_KEY, b64);
    return true;
  }
  // 4. Established chat, but this browser has no key. Never silently generate —
  //    that would start a separate chat the current members can't read. Ask for it.
  showKeyRequired();
  return false;
}

function showKeyRequired() {
  hide(locked);
  hide(console_);
  show(keyRequired);
  document.getElementById("keyRequiredApply").onclick = async () => {
    const v = document.getElementById("keyRequiredInput").value.trim();
    if (!v) return;
    try {
      await importKey(v); // validate
    } catch {
      return toast("That doesn't look like a valid key");
    }
    localStorage.setItem(GROUP_KEY, v);
    init(); // re-run; the key now resolves
  };
}

function wireKeyControls() {
  document.getElementById("copyKey").onclick = () =>
    copy(localStorage.getItem(GROUP_KEY), "Key copied");

  const importArea = document.getElementById("importArea");
  document.getElementById("importKeyBtn").onclick = () =>
    importArea.classList.toggle("hidden");

  document.getElementById("applyKey").onclick = async () => {
    const v = document.getElementById("importKeyInput").value.trim();
    if (!v) return;
    try {
      await importKey(v); // validate
    } catch {
      return toast("That doesn't look like a valid key");
    }
    localStorage.setItem(GROUP_KEY, v);
    refreshKeyUI();
    importArea.classList.add("hidden");
    toast("Key updated — new invites will use it");
  };
}

// ---- master admin link --------------------------------------------------

function masterLink() {
  return `${location.origin}/admin#token=${adminToken}&k=${localStorage.getItem(GROUP_KEY)}`;
}

function wireMasterLink() {
  document.getElementById("copyMaster").onclick = () =>
    copy(masterLink(), "Master link copied");
}

function refreshKeyUI() {
  document.getElementById("keyText").textContent = localStorage.getItem(GROUP_KEY);
  document.getElementById("masterLink").textContent = masterLink();
}

// ---- group name ---------------------------------------------------------

async function wireGroupName() {
  const input = document.getElementById("groupName");
  try {
    const { name } = await (await fetch("/api/group")).json();
    if (name) input.value = name;
  } catch {}
  document.getElementById("nameForm").onsubmit = async (e) => {
    e.preventDefault();
    const name = input.value.trim();
    if (!name) return;
    const res = await api("POST", "/api/admin/group", { name });
    toast(res.ok ? "Group name saved" : "Couldn't save name");
  };
}

// ---- notifications ------------------------------------------------------

function wireTestPush() {
  document.getElementById("testPush").onclick = async () => {
    const res = await api("POST", "/api/admin/test-push");
    if (!res.ok) return toast("Couldn't send test");
    const { sent } = await res.json();
    toast(`Test sent to ${sent} device(s)`);
  };
}

// ---- invites & people ---------------------------------------------------

function wireCreate() {
  document.getElementById("createForm").onsubmit = async (e) => {
    e.preventDefault();
    const label = document.getElementById("label").value.trim();
    const minted = await mintInvite(label, null);
    if (!minted) return;
    document.getElementById("label").value = "";
    showInviteModal(minted.link, label || "New invite");
    loadUsers();
  };
}

// Mint a single-use invite: generate the secret T client-side, wrap the group
// key under it, and store only {id, wrapped} server-side. Pass a userId to
// re-issue for an existing person (add/recover a device). Returns the link.
async function mintInvite(label, userId) {
  const groupKey = localStorage.getItem(GROUP_KEY);
  if (!groupKey) {
    toast("No chat key in this browser");
    return null;
  }
  const T = randomSecret();
  const { id, wrapKey } = await deriveInvite(T);
  const wrapped = await wrapGroupKey(groupKey, wrapKey);
  const res = await api("POST", "/api/admin/key-invites", {
    label,
    user_id: userId || "",
    id,
    wrapped,
  });
  if (!res.ok) {
    toast("Couldn't create invite");
    return null;
  }
  const slug = (label || "join").trim().replace(/[^\w]+/g, "-").replace(/^-+|-+$/g, "") || "join";
  return { link: `${location.origin}/join/${encodeURIComponent(slug)}#${T}` };
}

async function loadUsers() {
  const res = await api("GET", "/api/admin/users");
  if (res.ok) renderUsers((await res.json()).users || []);
}

function renderUsers(users) {
  const box = document.getElementById("people");
  box.innerHTML = "";
  if (!users.length) {
    box.innerHTML = `<p class="sub">No one yet. Invite someone above.</p>`;
    return;
  }
  for (const u of users) {
    const row = document.createElement("div");
    row.className = "invite";

    const meta = document.createElement("div");
    meta.className = "meta";
    const label = document.createElement("div");
    label.className = "label";
    label.textContent = u.label || "(no name)";
    const joined = u.devices > 0;
    const date = (t) => new Date(t * 1000).toLocaleDateString();
    const status = document.createElement("div");
    status.className = "status";
    if (joined) {
      const when = date(u.joined_at || u.created_at);
      status.textContent = u.devices > 1 ? `joined ${when} · ${u.devices} devices` : `joined ${when}`;
    } else if (u.pending) {
      status.textContent = `invited ${date(u.created_at)} · not joined yet`;
    } else {
      status.textContent = `invited ${date(u.created_at)} · link expired`;
    }
    meta.appendChild(label);
    meta.appendChild(status);
    row.appendChild(meta);

    // Both actions mint a fresh single-use link for this same person; the wording
    // reflects intent (add a device vs. re-send an invite that hasn't landed yet).
    // Any earlier link still works — the server can't revoke what it can't unlock.
    const reissue = document.createElement("button");
    reissue.className = "secondary";
    reissue.textContent = joined ? "New device link" : "Resend link";
    reissue.onclick = async () => {
      const minted = await mintInvite(u.label, u.id);
      if (minted) showInviteModal(minted.link, u.label || (joined ? "New device" : "Invite"));
    };
    row.appendChild(reissue);

    box.appendChild(row);
  }
}

// Show a scannable QR of an invite link, for joining in person. The QR encodes
// the FULL join link — including the #k= key fragment — so it's rendered here in
// the browser (never server-side, which would leak the key) and must be treated
// like the secret link: anyone who scans it can read the whole chat.
function showInviteModal(link, title) {
  // Full-screen, opaque takeover — hides the rest of the admin console so only
  // the QR is on screen (easier to scan, nothing sensitive shown behind it).
  const backdrop = document.createElement("div");
  backdrop.className = "qr-screen";
  const card = document.createElement("div");
  card.className = "card qr-modal";

  const h = document.createElement("h2");
  h.textContent = title ? `Invite: ${title}` : "Invite";
  card.appendChild(h);

  const note = document.createElement("p");
  note.className = "sub";
  note.textContent =
    "Scan to join. Anyone who scans it can read the whole chat, so treat it like the secret link.";
  card.appendChild(note);

  const wrap = document.createElement("div");
  wrap.className = "qr-wrap";
  try {
    wrap.appendChild(qrCanvas(link, { scale: 6, margin: 4 }));
  } catch {
    wrap.textContent = "This link is too long to show as a QR code.";
  }
  card.appendChild(wrap);

  // Show the full link too, so it can be selected and copied by hand if the
  // clipboard button is blocked. Tap to select all. It IS the secret — same
  // caveat as the QR: anyone with it can read the whole chat.
  const linkBox = document.createElement("div");
  linkBox.className = "key-box mono";
  linkBox.textContent = link;
  linkBox.onclick = () => {
    const range = document.createRange();
    range.selectNodeContents(linkBox);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  };
  card.appendChild(linkBox);

  const close = () => {
    backdrop.remove();
    document.removeEventListener("keydown", onKey);
  };
  const onKey = (e) => {
    if (e.key === "Escape") close();
  };

  const row = document.createElement("div");
  row.className = "row";
  const copyBtn = document.createElement("button");
  copyBtn.className = "secondary";
  copyBtn.textContent = "Copy link";
  // In-modal feedback: a toast would render behind this full-screen overlay.
  copyBtn.onclick = async () => {
    try {
      await navigator.clipboard.writeText(link);
      copyBtn.textContent = "Link copied ✓";
    } catch {
      copyBtn.textContent = "Select the link above to copy";
    }
    setTimeout(() => (copyBtn.textContent = "Copy link"), 2000);
  };
  const doneBtn = document.createElement("button");
  doneBtn.textContent = "Done";
  doneBtn.onclick = close;
  row.appendChild(copyBtn);
  row.appendChild(doneBtn);
  card.appendChild(row);

  backdrop.appendChild(card);
  backdrop.addEventListener("click", (e) => {
    if (e.target === backdrop) close();
  });
  document.addEventListener("keydown", onKey);
  document.body.appendChild(backdrop);
}

// ---- helpers ------------------------------------------------------------

function api(method, path, body) {
  return fetch(path, {
    method,
    headers: {
      Authorization: "Bearer " + adminToken,
      ...(body ? { "Content-Type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
}

function show(el) {
  el.classList.remove("hidden");
}

function hide(el) {
  el.classList.add("hidden");
}

async function copy(text, msg) {
  try {
    await navigator.clipboard.writeText(text);
    toast(msg);
  } catch {
    // Clipboard blocked (e.g. lost the user gesture) — no blocking dialog;
    // the link is in the list with its own Copy button.
    toast("Created — tap “Copy link” to copy it");
  }
}

let toastTimer;
function toast(msg) {
  const t = document.getElementById("toast");
  t.textContent = msg;
  t.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove("show"), 1800);
}
