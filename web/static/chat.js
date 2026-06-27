import { importKey, encrypt, decrypt } from "/static/crypto.js";
import {
  needsHomeScreen,
  pushSupported,
  pushAvailable,
  pushEnabled,
  pushDenied,
  isSubscribed,
  registerSW,
  subscribePush,
  unsubscribePush,
} from "/static/push.js";

const SESSION_KEY = "lchat_session";

const app = document.getElementById("app");
const session = loadSession();

route();

// Full-screen onboarding steps come before the chat feed: "Add to Home Screen"
// (iOS Safari) first, then "Enable notifications" once you've joined.
function route() {
  if (needsHomeScreen() && localStorage.getItem("lchat_a2hs") !== "done") {
    showAddToHomeScreen(afterA2HS);
  } else {
    afterA2HS();
  }
}

function afterA2HS() {
  if (!session) {
    showNoInvite();
  } else {
    boot(session).catch((err) => {
      console.error(err);
      showBanner("Something went wrong loading the chat.", true);
    });
  }
}

async function boot(session) {
  await registerSW(session);
  if (
    pushAvailable() &&
    Notification.permission === "default" &&
    localStorage.getItem("lchat_push") !== "done"
  ) {
    await onboardPush(session);
  }
  start(session);
}

// Full-screen "Add to Home Screen" onboarding step (iOS Safari only).
function showAddToHomeScreen(done) {
  app.innerHTML = "";
  app.appendChild(tpl("a2hs-tpl"));
  document.getElementById("a2hs-continue").onclick = () => {
    localStorage.setItem("lchat_a2hs", "done");
    app.innerHTML = "";
    done();
  };
}

// Full-screen "Enable notifications" onboarding step (after joining).
function onboardPush(session) {
  return new Promise((resolve) => {
    app.innerHTML = "";
    app.appendChild(tpl("push-tpl"));
    const finish = () => {
      localStorage.setItem("lchat_push", "done");
      app.innerHTML = "";
      resolve();
    };
    const enable = document.getElementById("push-enable");
    enable.onclick = async () => {
      enable.disabled = true;
      enable.textContent = "Enabling…";
      await subscribePush(session);
      finish();
    };
    document.getElementById("push-skip").onclick = finish;
  });
}

// Kebab settings menu: notifications toggle, change screen name, leave.
function setupMenu(session) {
  const menuBtn = document.getElementById("menu-btn");
  const menu = document.getElementById("menu");
  const who = document.getElementById("menu-who");
  who.textContent = `Signed in as ${session.name}`;

  const close = () => menu.classList.add("hidden");
  menuBtn.onclick = (e) => {
    e.stopPropagation();
    menu.classList.toggle("hidden");
    if (!menu.classList.contains("hidden")) refreshNotifItem();
  };
  document.addEventListener("click", (e) => {
    if (e.target !== menuBtn && !menu.contains(e.target)) close();
  });

  refreshNotifItem();
  document.getElementById("menu-notif").onclick = async (e) => {
    e.stopPropagation();
    const item = document.getElementById("menu-notif");
    if (item.classList.contains("disabled")) return;
    item.textContent = "…";
    if ((await isSubscribed()) && pushEnabled()) {
      await unsubscribePush();
    } else if (pushAvailable()) {
      await subscribePush(session);
    }
    refreshNotifItem();
  };

  document.getElementById("menu-rename").onclick = (e) => {
    e.stopPropagation();
    close();
    const next = (prompt("Your screen name:", session.name) || "").trim();
    if (next && next !== session.name) {
      session.name = next.slice(0, 32);
      localStorage.setItem(SESSION_KEY, JSON.stringify(session));
      who.textContent = `Signed in as ${session.name}`;
    }
  };

  document.getElementById("menu-leave").onclick = (e) => {
    e.stopPropagation();
    if (confirm("Leave this chat on this device? You'll need your link to rejoin.")) {
      localStorage.removeItem(SESSION_KEY);
      location.reload();
    }
  };
}

async function refreshNotifItem() {
  const item = document.getElementById("menu-notif");
  if (!item) return;
  item.classList.remove("disabled");
  if (needsHomeScreen()) {
    item.textContent = "🔔 Add to Home Screen for alerts";
    item.classList.add("disabled");
  } else if (!pushSupported()) {
    item.style.display = "none";
  } else if (pushDenied()) {
    item.textContent = "🔕 Notifications blocked";
    item.title = "Turn them back on in your browser/OS settings";
    item.classList.add("disabled");
  } else if ((await isSubscribed()) && pushEnabled()) {
    item.textContent = "🔔 Notifications: On";
  } else {
    item.textContent = "🔔 Turn on notifications";
  }
}

// No session (e.g. opened directly, or an installed iOS PWA which has its own
// storage). Let the user paste their invite link as text — pasted text keeps the
// #key fragment, which navigating to the link in an installed PWA can't.
function showNoInvite() {
  app.appendChild(tpl("noinvite-tpl"));
  const linkInput = document.getElementById("link");
  const nameInput = document.getElementById("name");
  const err = document.getElementById("join-err");
  const showErr = (m) => {
    err.textContent = m;
    err.classList.remove("hidden");
  };

  const parse = (text) => {
    try {
      const u = new URL(text.trim());
      const token = u.pathname.split("/").filter(Boolean).pop();
      const key = new URLSearchParams(u.hash.slice(1)).get("k");
      return token && key ? { token, key } : null;
    } catch {
      return null;
    }
  };

  // Pre-fill the screen name from the invite's label, if the field is empty.
  linkInput.addEventListener("change", async () => {
    const p = parse(linkInput.value);
    if (!p || nameInput.value.trim()) return;
    try {
      const info = await (await fetch(`/api/invite/${encodeURIComponent(p.token)}`)).json();
      if (info.label) nameInput.value = info.label;
    } catch {}
  });

  document.getElementById("paste-join").onsubmit = async (e) => {
    e.preventDefault();
    err.classList.add("hidden");
    const p = parse(linkInput.value);
    if (!p) return showErr("That doesn't look like a valid invite link.");
    const name = nameInput.value.trim();
    if (!name) return showErr("Please enter a screen name.");
    try {
      await importKey(p.key);
    } catch {
      return showErr("This link's secret key is malformed.");
    }
    let info;
    try {
      info = await (await fetch(`/api/invite/${encodeURIComponent(p.token)}`)).json();
    } catch {
      return showErr("Couldn't reach the server. Try again.");
    }
    if (!info.ok) {
      return showErr(info.revoked ? "This invite was turned off." : "This invite link is invalid.");
    }
    try {
      await fetch(`/api/invite/${encodeURIComponent(p.token)}/claim`, { method: "POST" });
    } catch {}
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token: p.token, key: p.key, name }));
    location.reload();
  };
}

function loadSession() {
  try {
    const s = JSON.parse(localStorage.getItem(SESSION_KEY) || "null");
    if (s && s.token && s.key && s.name) return s;
  } catch {}
  return null;
}

function tpl(id) {
  return document.getElementById(id).content.cloneNode(true);
}

async function start(session) {
  app.innerHTML = "";
  app.appendChild(tpl("chat-tpl"));

  const key = await importKey(session.key);
  const feed = document.getElementById("feed");

  setupMenu(session);

  const seen = new Set();
  let lastId = 0;

  async function render(msg) {
    if (seen.has(msg.id)) return;
    seen.add(msg.id);
    if (msg.id > lastId) lastId = msg.id;
    let payload;
    try {
      payload = await decrypt(key, msg.blob);
    } catch {
      return; // wrong key or corrupt — skip
    }
    const mine = payload.name === session.name;
    const el = document.createElement("div");
    el.className = "msg " + (mine ? "me" : "them");
    if (!mine) {
      const n = document.createElement("div");
      n.className = "name";
      n.textContent = payload.name;
      el.appendChild(n);
    }
    const bubble = document.createElement("div");
    bubble.className = "bubble";
    bubble.textContent = payload.text;
    el.appendChild(bubble);
    const t = document.createElement("div");
    t.className = "time";
    t.textContent = formatTime(payload.ts || msg.created_at * 1000);
    el.appendChild(t);

    const atBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
    feed.appendChild(el);
    if (atBottom || mine) feed.scrollTop = feed.scrollHeight;
  }

  // 1) Load recent history.
  const history = await fetchMessages(session.token, 0);
  for (const m of history) await render(m);
  feed.scrollTop = feed.scrollHeight;

  // 2) Live updates over WebSocket, with reconnect + gap fill.
  let ws;
  function connect() {
    const proto = location.protocol === "https:" ? "wss" : "ws";
    ws = new WebSocket(`${proto}://${location.host}/ws?token=${encodeURIComponent(session.token)}`);
    ws.onopen = async () => {
      showBanner("", false);
      // Fill anything missed while disconnected.
      const missed = await fetchMessages(session.token, lastId);
      for (const m of missed) await render(m);
    };
    ws.onmessage = (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === "msg") render(msg);
      } catch {}
    };
    ws.onclose = () => {
      showBanner("Reconnecting…", false);
      setTimeout(connect, 1500);
    };
    ws.onerror = () => ws.close();
  }
  connect();

  // 3) Sending.
  const form = document.getElementById("composer");
  const input = document.getElementById("text");
  form.onsubmit = async (e) => {
    e.preventDefault();
    const text = input.value.trim();
    if (!text || !ws || ws.readyState !== WebSocket.OPEN) return;
    input.value = "";
    const blob = await encrypt(key, { name: session.name, text, ts: Date.now() });
    ws.send(JSON.stringify({ type: "msg", blob }));
  };
  input.focus();
}

async function fetchMessages(token, after) {
  const res = await fetch(`/api/messages?token=${encodeURIComponent(token)}&after=${after}`);
  if (!res.ok) return [];
  const data = await res.json();
  return data.messages || [];
}

function formatTime(ms) {
  const d = new Date(ms);
  return d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}

function showBanner(text, warn) {
  const b = document.getElementById("banner");
  if (!b) return;
  b.textContent = text;
  b.classList.toggle("hidden", !text);
  b.classList.toggle("warn", !!warn);
}
