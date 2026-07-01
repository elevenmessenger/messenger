import { randomSecret, deriveInvite } from "/static/crypto.js";
import { qrCanvas } from "/static/qrcode.js";

const ADMIN_KEY = "lchat_admin_token";

// The admin token authorises roster management only — it is NOT a decryption key.
// There's no instance-wide chat key (each thread has its own); see
// docs/threads-and-dms.md. The token rides in the #fragment so it isn't sent on load.
const hash = new URLSearchParams(location.hash.slice(1));
const fragToken = hash.get("token");
if (fragToken) {
  localStorage.setItem(ADMIN_KEY, fragToken);
  history.replaceState(null, "", location.pathname); // scrub URL bar
}
const adminToken = localStorage.getItem(ADMIN_KEY);

const locked = document.getElementById("locked");
const console_ = document.getElementById("console");

init();

async function init() {
  if (!adminToken) return show(locked);

  // Verify the token by hitting an admin-only endpoint.
  const res = await api("GET", "/api/admin/users");
  if (!res.ok) {
    localStorage.removeItem(ADMIN_KEY);
    return show(locked);
  }
  hide(locked);
  show(console_);

  document.getElementById("masterLink").textContent = `${location.origin}/admin#token=${adminToken}`;
  document.getElementById("copyMaster").onclick = () =>
    copy(`${location.origin}/admin#token=${adminToken}`, "Admin link copied");
  wireGroupName();
  wireTestPush();
  wireCreate();
  wireCreateAgent();
  renderUsers((await res.json()).users || []);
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

// Adding an agent is a deliberate, separate action from inviting a person: it
// mints an invite flagged as an agent, so the joiner is badged as a bot. The
// sidecar consumes this link to provision the bot's identity.
function wireCreateAgent() {
  document.getElementById("agentForm").onsubmit = async (e) => {
    e.preventDefault();
    const name = document.getElementById("agentLabel").value.trim();
    const config = {
      model: document.getElementById("agentModel").value,
      system_prompt: document.getElementById("agentPrompt").value.trim(),
      docs: document.getElementById("agentDocs").value.trim(),
    };
    const minted = await mintInvite(name, null, true, config);
    if (!minted) return;
    document.getElementById("agentLabel").value = "";
    document.getElementById("agentModel").value = "";
    document.getElementById("agentPrompt").value = "";
    document.getElementById("agentDocs").value = "";
    showInviteModal(minted.link, name || "New agent");
    loadUsers();
  };
}

// Mint a single-use invite: generate the secret T client-side, wrap the group
// key under it, and store only {id, wrapped} server-side. Pass a userId to
// re-issue for an existing person (add/recover a device). Returns the link.
async function mintInvite(label, userId, agent, config) {
  // Auth-only invite (threads model): no instance-wide key to wrap — the joiner
  // generates their own user keypair on join. See docs/threads-and-dms.md.
  const T = randomSecret();
  const { id } = await deriveInvite(T);
  const res = await api("POST", "/api/admin/key-invites", {
    label,
    user_id: userId || "",
    id,
    wrapped: "",
    agent: !!agent,
    ...(config || {}), // model, system_prompt, docs — agent only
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
