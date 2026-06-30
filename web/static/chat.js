import {
  importKey,
  encrypt,
  decrypt,
  encryptBytes,
  decryptBytes,
  randomSecret,
  deriveInvite,
  wrapGroupKey,
  unwrapGroupKey,
} from "/static/crypto.js";
import { qrCanvas } from "/static/qrcode.js";
import { shouldSend } from "/static/ui.js";
import { tokenizeText, formatBytes, replySnippet, emojiOnlyCount, typingSummary } from "/static/format.js";
import { MESSAGE_TYPE_CHAT, MESSAGE_TYPE_TYPING, acceptsMessageType } from "/static/message.js";

const MAX_UPLOAD = 10 * 1024 * 1024; // keep in step with maxUploadBytes (main.go)
const MAX_IMAGE_DIM = 2048; // long-edge cap; bigger images are downscaled in-browser
const PAGE_SIZE = 100; // messages per history page (initial load + scroll-up paging)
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
  idbSet,
} from "/static/push.js";

const SESSION_KEY = "lchat_session";

// The fixed reaction set, matching the server allowlist (hub.go).
const REACTIONS = ["👍", "❤️", "😂", "😮", "😢", "🎉"];

// How long after sending you may still edit a message. Mirrors editWindow on the
// server (hub.go), which is the real enforcement — this only gates the UI.
const EDIT_WINDOW_MS = 15 * 60 * 1000;

// Typing indicators. While you're typing we re-broadcast every TYPING_INTERVAL_MS
// so others know you're still at it; each beat tells them to keep showing it for
// TYPING_EXPIRY_S. The expiry is comfortably longer than the beat so a single
// late/dropped beat doesn't make the indicator flicker, and once you stop the
// receivers clear it on their own (no explicit "stopped" message needed).
const TYPING_INTERVAL_MS = 10000;
const TYPING_EXPIRY_S = 15;

// Open a new burst with a centered time separator when consecutive messages are
// more than this far apart (or land on a different day) — rather than stamping
// every message. An exact per-message time is still available on hover (desktop).
const TIME_SEPARATOR_GAP_MS = 15 * 60 * 1000;

// A crisp, optically-centered close icon (the "×" text glyph sits high in its box).
const ICON_X =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" ' +
  'stroke-linecap="round" aria-hidden="true">' +
  '<line x1="6" y1="6" x2="18" y2="18"></line>' +
  '<line x1="18" y1="6" x2="6" y2="18"></line></svg>';

// Curved reply arrow, used in the message action menu and the composer banner.
const ICON_REPLY =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<polyline points="9 17 4 12 9 7"></polyline>' +
  '<path d="M20 18v-2a4 4 0 0 0-4-4H4"></path></svg>';

// Pencil, used for the Edit action in the message menu and the composer banner.
const ICON_EDIT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M12 20h9"></path>' +
  '<path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z"></path></svg>';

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

// Re-show the Add-to-Home-Screen instructions as a dismissible modal (from the menu),
// without tearing down the live chat.
function showA2HSInstructions() {
  const backdrop = document.createElement("div");
  backdrop.className = "modal-backdrop";
  backdrop.appendChild(tpl("a2hs-tpl"));
  const btn = backdrop.querySelector("#a2hs-continue");
  if (btn) {
    btn.textContent = "Got it";
    btn.classList.remove("secondary");
    btn.onclick = () => backdrop.remove();
  }
  backdrop.addEventListener("click", (e) => {
    if (e.target === backdrop) backdrop.remove();
  });
  document.body.appendChild(backdrop);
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
    const note = document.getElementById("push-note");
    enable.onclick = async () => {
      enable.disabled = true;
      enable.textContent = "Enabling…";
      const result = await subscribePush(session);
      if (result === "on") {
        finish();
        return;
      }
      // Didn't actually turn on — don't pretend it did. Let them retry or skip.
      enable.disabled = false;
      enable.textContent = "Try again";
      if (note) {
        note.textContent =
          result === "denied"
            ? "Notifications are blocked. You can turn them on later from the ⋮ menu."
            : "Couldn't turn on notifications just now. Try again, or enable them later from the ⋮ menu.";
        note.classList.remove("hidden");
      }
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
    if (needsHomeScreen()) {
      close();
      showA2HSInstructions();
      return;
    }
    if (pushDenied()) {
      close();
      showBlockedInstructions();
      return;
    }
    if (!pushAvailable()) return;
    const item = document.getElementById("menu-notif");
    // Request permission FIRST, still inside the click gesture — Safari rejects
    // requestPermission() if it's called after an await (e.g. an IndexedDB read).
    if (Notification.permission === "default") {
      let perm;
      try {
        perm = await Notification.requestPermission();
      } catch {}
      if (perm !== "granted") {
        refreshNotifItem();
        return;
      }
    }
    item.textContent = "…";
    if ((await isSubscribed()) && pushEnabled()) {
      await unsubscribePush();
    } else {
      await subscribePush(session);
    }
    refreshNotifItem();
  };

  document.getElementById("menu-refresh").onclick = (e) => {
    e.stopPropagation();
    location.reload();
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

  document.getElementById("menu-add-device").onclick = async (e) => {
    e.stopPropagation();
    close();
    await addDevice(session);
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
  item.style.display = "";
  if (needsHomeScreen()) {
    item.textContent = "🔔 Add to Home Screen for alerts";
  } else if (!pushSupported()) {
    item.style.display = "none";
  } else if (pushDenied()) {
    item.textContent = "🔕 Notifications blocked — how to fix";
  } else if ((await isSubscribed()) && pushEnabled()) {
    item.textContent = "🔔 Notifications: On";
  } else {
    item.textContent = "🔔 Turn on notifications";
  }
}

// Full-screen image viewer. Reuses the already-decrypted object URL, so there's
// no re-fetch. Closes on click, the × button, or Escape.
function openLightbox(src, alt) {
  const backdrop = document.createElement("div");
  backdrop.className = "lightbox";

  const img = document.createElement("img");
  img.src = src;
  img.alt = alt || "";
  backdrop.appendChild(img);

  const closeBtn = document.createElement("button");
  closeBtn.className = "lightbox-close";
  closeBtn.setAttribute("aria-label", "Close");
  closeBtn.innerHTML = ICON_X;
  backdrop.appendChild(closeBtn);

  const onKey = (e) => {
    if (e.key === "Escape") close();
  };
  function close() {
    backdrop.remove();
    document.removeEventListener("keydown", onKey);
  }
  backdrop.addEventListener("click", close);
  document.addEventListener("keydown", onKey);
  document.body.appendChild(backdrop);
}

// Mint a fresh single-use invite for the current user's OWN account (add another
// device). The browser wraps the key it already holds; the server stays blind.
async function addDevice(session) {
  let link;
  try {
    const T = randomSecret();
    const { id, wrapKey } = await deriveInvite(T);
    const wrapped = await wrapGroupKey(session.key, wrapKey);
    const res = await fetch("/api/device-invites", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: session.token, label: session.name, id, wrapped }),
    });
    if (!res.ok) throw new Error("server");
    const slug =
      (session.name || "device").trim().replace(/[^\w]+/g, "-").replace(/^-+|-+$/g, "") || "device";
    // Carry your name in the fragment (after the secret) so your other device
    // joins as you without re-typing it. The fragment is never sent to the
    // server, so the name stays private. "~" can't appear in T (base64url).
    link = `${location.origin}/join/${encodeURIComponent(slug)}#${T}~${encodeURIComponent(session.name)}`;
  } catch {
    showBanner("Couldn't create a device link. Try again.", true);
    return;
  }
  showDeviceLinkModal(link);
}

function showDeviceLinkModal(link) {
  const backdrop = document.createElement("div");
  backdrop.className = "qr-screen";
  const card = document.createElement("div");
  card.className = "card qr-modal";

  const h = document.createElement("h2");
  h.textContent = "Add a device";
  card.appendChild(h);

  const note = document.createElement("p");
  note.className = "sub";
  note.textContent =
    "Open this on your other device, or scan the QR. It works once — anyone who uses it joins as you, so keep it to yourself.";
  card.appendChild(note);

  const wrap = document.createElement("div");
  wrap.className = "qr-wrap";
  try {
    wrap.appendChild(qrCanvas(link, { scale: 6, margin: 4 }));
  } catch {
    wrap.textContent = "Couldn't render a QR code.";
  }
  card.appendChild(wrap);

  // Show the full link too, so it can be selected/copied by hand. Tap to select.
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

// Generic dismissible modal (used for the "blocked" recovery instructions).
function openModal(innerHTML) {
  const backdrop = document.createElement("div");
  backdrop.className = "modal-backdrop";
  backdrop.innerHTML =
    `<div class="center"><div class="card onboard">${innerHTML}` +
    `<div class="row"><button class="modal-close">Got it</button></div></div></div>`;
  backdrop.querySelector(".modal-close").onclick = () => backdrop.remove();
  backdrop.addEventListener("click", (e) => {
    if (e.target === backdrop) backdrop.remove();
  });
  document.body.appendChild(backdrop);
}

function showBlockedInstructions() {
  openModal(
    `<div class="onboard-icon">🔕</div>` +
      `<h1>Notifications are blocked</h1>` +
      `<p>Your browser is blocking notifications for this site. To turn them on:</p>` +
      `<ol class="steps">` +
      `<li><strong>Chrome / Edge:</strong> click the site-info icon left of the address bar → Notifications → Allow.</li>` +
      `<li><strong>Safari:</strong> Safari → Settings → Websites → Notifications → set this site to Allow.</li>` +
      `<li><strong>Firefox:</strong> click the lock icon → clear the blocked Notifications permission.</li>` +
      `<li>Reload, then choose <strong>Turn on notifications</strong>.</li>` +
      `</ol>`
  );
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

  // Parse a pasted link into one of two shapes (see docs/invite-redesign.md):
  //   legacy: /join/<token>#k=<key>        key carried directly in the fragment
  //   new:    /join/<label>#<T>[~<name>]   T unwraps a server-stored key; the
  //                                        optional ~name is a device-add link
  //                                        that already knows who you are.
  const parse = (text) => {
    try {
      const u = new URL(text.trim());
      const seg = decodeURIComponent(u.pathname.split("/").filter(Boolean).pop() || "");
      const frag = u.hash.slice(1);
      if (new URLSearchParams(frag).get("k")) {
        return { kind: "legacy", token: seg, key: new URLSearchParams(frag).get("k") };
      }
      if (!frag) return null;
      const i = frag.indexOf("~"); // "~" can't appear in T (base64url)
      const T = i < 0 ? frag : frag.slice(0, i);
      let name = "";
      if (i >= 0) {
        try {
          name = decodeURIComponent(frag.slice(i + 1));
        } catch {}
      }
      return { kind: "new", T, name, slug: seg };
    } catch {
      return null;
    }
  };

  let joining = false;
  let autoTried = "";

  // The screen name is a first-time-join thing: keep the field hidden until a
  // pasted link turns out to need one. A device-add link already knows who you
  // are, so it never appears for that.
  function revealName(defaultName) {
    const wasHidden = nameInput.classList.contains("hidden");
    if (wasHidden) {
      nameInput.classList.remove("hidden");
      const intro = document.getElementById("join-intro");
      if (intro) intro.textContent = "Almost there — pick a screen name.";
    }
    if (defaultName && !nameInput.value.trim()) nameInput.value = defaultName;
    if (wasHidden) nameInput.focus();
  }

  // On paste: a device-add link already carries your name, so just join.
  // A first-time invite (admin link or legacy) reveals the name field instead.
  const onLink = async () => {
    const raw = linkInput.value;
    const p = parse(raw);
    if (!p) return;
    if (p.kind === "new" && p.name) {
      if (joining || autoTried === raw) return;
      autoTried = raw;
      err.classList.add("hidden");
      joining = true;
      await joinNew(p, p.name);
      joining = false;
      return;
    }
    if (!nameInput.classList.contains("hidden")) return revealName("");
    if (p.kind === "new") return revealName(p.slug || "");
    let label = "";
    try {
      label = (await (await fetch(`/api/invite/${encodeURIComponent(p.token)}`)).json()).label || "";
    } catch {}
    revealName(label);
  };
  linkInput.addEventListener("input", onLink);
  linkInput.addEventListener("change", onLink);

  document.getElementById("paste-join").onsubmit = async (e) => {
    e.preventDefault();
    err.classList.add("hidden");
    const p = parse(linkInput.value);
    if (!p) return showErr("That doesn't look like a valid invite link.");
    if (joining) return;
    // Device-add link: no name needed — just join.
    if (p.kind === "new" && p.name) {
      joining = true;
      await joinNew(p, p.name);
      joining = false;
      return;
    }
    // First-time join needs a name; reveal the field before joining.
    if (nameInput.classList.contains("hidden")) return onLink();
    joining = true;
    if (p.kind === "legacy") await joinLegacy(p);
    else await joinNew(p, nameInput.value);
    joining = false;
  };

  async function joinLegacy(p) {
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
  }

  async function joinNew(p, rawName) {
    const name = (rawName || "").trim();
    if (!name) return showErr("Please enter a screen name.");
    let id, wrapKey;
    try {
      ({ id, wrapKey } = await deriveInvite(p.T));
    } catch {
      return showErr("This link's secret is malformed.");
    }
    let info;
    try {
      info = await (await fetch(`/api/key-invite/${encodeURIComponent(id)}`)).json();
    } catch {
      return showErr("Couldn't reach the server. Try again.");
    }
    if (!info.ok || !info.wrapped) {
      return showErr("This invite has been used or is no longer valid. Ask for a new one.");
    }
    let key;
    try {
      key = await unwrapGroupKey(info.wrapped, wrapKey);
      await importKey(key); // sanity-check the unwrapped key
    } catch {
      return showErr("Couldn't unlock this invite (wrong or corrupt secret).");
    }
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
      return showErr("Couldn't reach the server. Try again.");
    }
    if (!claim.ok || !claim.token) {
      return showErr("This invite was just used. Ask for a new one.");
    }
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token: claim.token, key, name }));
    location.reload();
  }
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

  // The native shell (iOS/macOS) embeds only the message feed: it draws the title
  // bar and composer itself, so hide the web header + composer and go full-width
  // (rules live in style.css), and expose send hooks its native composer drives.
  // The app sets window.__lchatEmbed before load; `?embed=1` is an equivalent
  // trigger for testing the embedded layout in a plain browser. Normal browsers
  // hit neither, so this is a no-op on the web.
  const embedded =
    window.__lchatEmbed === true ||
    new URLSearchParams(location.search).get("embed") === "1";
  if (embedded) document.body.classList.add("native-embed");

  const key = await importKey(session.key);
  const feed = document.getElementById("feed");
  const isCoarse =
    window.matchMedia && window.matchMedia("(pointer: coarse)").matches;

  // Declared up here so the heartbeat can reach it once connect() assigns it.
  let ws = null;

  // Heartbeat: stamp "active" while the app is visible. The service worker reads
  // this (IndexedDB) to suppress notifications on THIS device; the WS "active"
  // signal lets the server suppress them on your OTHER devices too (so a chat
  // you're reading on desktop doesn't also buzz your phone). Stamp 0 when hidden
  // so notifications resume the moment you leave.
  const markActive = () => {
    const visible = document.visibilityState === "visible";
    idbSet("lastActiveAt", visible ? Date.now() : 0).catch(() => {});
    if (visible && ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify({ type: "active" }));
    }
  };
  markActive();
  setInterval(markActive, 3000);
  document.addEventListener("visibilitychange", markActive);
  window.addEventListener("focus", markActive);

  setupMenu(session);

  const seen = new Set();
  let lastId = 0;

  // Reaction state, keyed by message id:
  //   reactionState: latest [{emoji, count}] from the server
  //   myReactions:   Set of emojis *this* user has applied (drives the toggle UI)
  //   reactionEls:   the per-message DOM container to repaint
  const reactionState = new Map();
  const myReactions = new Map();
  const reactionEls = new Map();

  // Editing state, keyed by message id:
  //   msgPayloads:  the decrypted payload (so editing can preserve name/ts/etc.)
  //   msgCreatedAt: server created_at (seconds) for the client-side edit-window check
  const msgPayloads = new Map();
  const msgCreatedAt = new Map();

  // Reply threading, keyed by the parent's message id:
  //   replyCounts:   how many replies a message has (drives the "N Replies" tag)
  //   replyCountEls: the per-message tag element to repaint
  const replyCounts = new Map();
  const replyCountEls = new Map();

  // Typing indicators: sender name -> epoch ms at which their "typing" lapses. A
  // fresh beat from a sender replaces their entry (extending the expiry); a sweep
  // prunes lapsed entries so the line clears even if someone vanishes mid-type.
  const typingEl = document.getElementById("typing");
  const typingUntil = new Map();
  let typingSweep = null;

  function renderTyping() {
    if (!typingEl) return;
    const wasAtBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
    const names = [...typingUntil.keys()];
    typingEl.textContent = typingSummary(names); // textContent: names are untrusted
    typingEl.classList.toggle("hidden", names.length === 0);
    // The line occupies height below the feed; keep the latest message visible
    // rather than letting it slip under the indicator as it appears.
    if (wasAtBottom) feed.scrollTop = feed.scrollHeight;
  }

  // Run a 1s sweep only while someone's typing; it prunes lapsed entries and
  // stops itself once the line is empty (no idle timer when the chat is quiet).
  function ensureTypingSweep() {
    if (typingSweep) return;
    typingSweep = setInterval(() => {
      const now = Date.now();
      let changed = false;
      for (const [name, until] of typingUntil) {
        if (until <= now) {
          typingUntil.delete(name);
          changed = true;
        }
      }
      if (changed) renderTyping();
      if (typingUntil.size === 0) {
        clearInterval(typingSweep);
        typingSweep = null;
      }
    }, 1000);
  }

  // A received typing beat: decrypt to learn who, ignore our own echo, and (re)set
  // that sender's expiry to now + their requested duration.
  async function onTyping(msg) {
    let payload;
    try {
      payload = await decrypt(key, msg.blob);
    } catch {
      return; // wrong key or corrupt — ignore
    }
    if (!payload || !payload.name || payload.name === session.name) return;
    const secs = Math.min(Math.max(Number(payload.expiry) || 0, 0), 60); // clamp; bad input → 0
    if (!secs) return;
    typingUntil.set(payload.name, Date.now() + secs * 1000);
    renderTyping();
    ensureTypingSweep();
  }

  // Loading spinner, shown only if the initial load/decrypt is slow (>500ms).
  let chatLoadingEl = null;
  function showChatLoading() {
    if (chatLoadingEl) return;
    const wrap = app.querySelector(".feed-wrap");
    if (!wrap) return;
    chatLoadingEl = document.createElement("div");
    chatLoadingEl.className = "chat-loading";
    chatLoadingEl.innerHTML = '<div class="spinner"></div>';
    wrap.appendChild(chatLoadingEl);
  }
  function hideChatLoading() {
    if (chatLoadingEl) chatLoadingEl.remove();
    chatLoadingEl = null;
  }

  function bumpReplyCount(parentId) {
    const n = (replyCounts.get(parentId) || 0) + 1;
    replyCounts.set(parentId, n);
    paintReplyCount(parentId);
  }

  function paintReplyCount(parentId) {
    const el = replyCountEls.get(parentId);
    const n = replyCounts.get(parentId) || 0;
    if (!el) return; // parent older than the loaded window — nothing to mark
    el.textContent = n === 1 ? "1 Reply" : n + " Replies";
    el.hidden = n === 0;
  }

  // Smooth-scroll to a quoted message and flash it. No-op if the parent has
  // scrolled out of the loaded history.
  function scrollToMessage(id) {
    const target = feed.querySelector('[data-id="' + id + '"]');
    if (!target) return;
    target.scrollIntoView({ behavior: "smooth", block: "center" });
    target.classList.remove("flash");
    void target.offsetWidth; // restart the animation if it's still mid-flash
    target.classList.add("flash");
  }

  // A tappable quote of the message being replied to, shown above the reply.
  function buildReplyQuote(rt) {
    const q = document.createElement("button");
    q.type = "button";
    q.className = "reply-quote";
    const who = document.createElement("div");
    who.className = "reply-quote-name";
    who.textContent = rt.name || "";
    const txt = document.createElement("div");
    txt.className = "reply-quote-text";
    txt.textContent = rt.snippet || "";
    q.appendChild(who);
    q.appendChild(txt);
    q.onclick = () => scrollToMessage(rt.id);
    return q;
  }

  // (Re)build a message's content column from its decrypted payload: reply quote,
  // text bubble, attachments, link preview. Shared by initial render and by edits
  // (which replace the text in place), so it always reflects the current payload.
  function fillContent(content, payload) {
    content.innerHTML = "";
    if (payload.replyTo) content.appendChild(buildReplyQuote(payload.replyTo));
    const hasAttachments = Array.isArray(payload.attachments) && payload.attachments.length > 0;
    if (payload.text) {
      const bubble = document.createElement("div");
      // A message that's nothing but a few emoji renders large and bubble-less
      // (à la Messages). Anything alongside it — an attachment — makes it a
      // normal captioned message, so it keeps its bubble.
      const jumbo = !hasAttachments && emojiOnlyCount(payload.text) > 0;
      bubble.className = jumbo ? "bubble jumbo-emoji" : "bubble";
      appendText(bubble, payload.text);
      content.appendChild(bubble);
    }
    if (Array.isArray(payload.attachments)) {
      for (const att of payload.attachments) content.appendChild(renderAttachment(att));
    }
    if (payload.text) addLinkPreview(content, payload.text);
  }

  // Nearest .msg sibling skipping any .time-sep elements between messages.
  function prevMsgOf(el) {
    let p = el && el.previousElementSibling;
    while (p && !p.classList.contains("msg")) p = p.previousElementSibling;
    return p;
  }
  function nextMsgOf(el) {
    let n = el && el.nextElementSibling;
    while (n && !n.classList.contains("msg")) n = n.nextElementSibling;
    return n;
  }

  // Two messages belong to the same run if same sender within the same minute.
  function sameGroup(a, b) {
    return (
      !!a &&
      !!b &&
      a.classList &&
      a.classList.contains("msg") &&
      b.classList &&
      b.classList.contains("msg") &&
      a.dataset.sender === b.dataset.sender &&
      a.dataset.minute === b.dataset.minute
    );
  }

  // A continuation (same run as the message directly above) gets a tighter top
  // gap (.cont). A time separator between two messages breaks the run, so using
  // previousElementSibling (not prevMsgOf) is correct here.
  //
  // Also collapse repeated sender names: a "them" message shows its name only
  // when the sender differs from the previous message, or a time separator
  // precedes it — so a run from one person is labelled once.
  function refreshGrouping(el) {
    if (!el || !el.classList || !el.classList.contains("msg")) return;
    el.classList.toggle("cont", sameGroup(el.previousElementSibling, el));
    const name = el.querySelector(":scope > .name");
    if (name) {
      const prevSib = el.previousElementSibling;
      const afterSeparator = !!prevSib && prevSib.classList.contains("time-sep");
      const prev = prevMsgOf(el);
      const sameSender = !!prev && prev.dataset.sender === el.dataset.sender;
      name.style.display = !afterSeparator && sameSender ? "none" : "";
    }
  }

  // Ensure the right separator (or none) sits before `el`, based on the gap to the
  // previous message. Computed from DOM neighbours so it stays correct as history
  // pages prepend above and live messages append below. `el.dataset.t` is the
  // message time (ms).
  function refreshSeparator(el) {
    if (!el || !el.classList || !el.classList.contains("msg")) return;
    const prev = prevMsgOf(el);
    const existing =
      el.previousElementSibling && el.previousElementSibling.classList.contains("time-sep")
        ? el.previousElementSibling
        : null;
    const curT = Number(el.dataset.t);
    let show, withDay;
    if (!prev) {
      show = true; // the oldest loaded message always opens with a dated separator
      withDay = true;
    } else {
      const newDay = !sameDay(curT, Number(prev.dataset.t));
      show = newDay || curT - Number(prev.dataset.t) > TIME_SEPARATOR_GAP_MS;
      withDay = newDay;
    }
    if (show) {
      const sep = buildTimeSeparator(curT, withDay);
      if (existing) existing.replaceWith(sep);
      else el.parentNode.insertBefore(sep, el);
    } else if (existing) {
      existing.remove();
    }
  }

  // Desktop-only: a reply icon that reveals beside the bubble on hover, so reply
  // is discoverable without the press-and-hold. (Touch uses double-tap instead.)
  function buildHoverReply(meta) {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "reply-hover";
    b.innerHTML = ICON_REPLY;
    b.setAttribute("aria-label", "Reply");
    b.onclick = (e) => {
      e.stopPropagation();
      startReply(meta);
    };
    return b;
  }

  // Desktop-only edit icon, mirroring buildHoverReply. Only built for your own
  // messages that are still in the edit window (see render).
  function buildHoverEdit(id) {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "edit-hover";
    b.innerHTML = ICON_EDIT;
    b.setAttribute("aria-label", "Edit");
    b.onclick = (e) => {
      e.stopPropagation();
      startEdit(id);
    };
    return b;
  }

  // Build a message's content column: text bubble, hover reply/edit icons, the
  // hover-revealed exact time, and a persistent "Edited" label. Shared by render
  // and applyEdit (which rebuilds content in place), since fillContent clears it.
  function decorateContent(content, id, createdAt, payload, mine, edited) {
    fillContent(content, payload);
    if (!isCoarse) {
      content.appendChild(buildHoverReply({ id, name: payload.name, snippet: replySnippet(payload) }));
      const remaining = createdAt * 1000 + EDIT_WINDOW_MS - Date.now();
      if (mine && remaining > 0) {
        const editBtn = buildHoverEdit(id);
        content.appendChild(editBtn);
        setTimeout(() => editBtn.remove(), remaining);
      }
    }
    // Exact time, revealed on hover (desktop), tucked beyond the hover icons.
    const t = document.createElement("div");
    t.className = "msg-time";
    t.textContent = formatTime(payload.ts || createdAt * 1000);
    content.appendChild(t);
    // Persistent "Edited" label (the day/time context lives in the separators).
    if (edited) {
      const tag = document.createElement("div");
      tag.className = "edited-tag";
      tag.textContent = "Edited";
      content.appendChild(tag);
    }
  }

  // opts.before: insert before this node (for prepending older history).
  // opts.noScroll: don't auto-scroll (batch loads handle scrolling themselves).
  async function render(msg, opts = {}) {
    if (seen.has(msg.id)) return;
    seen.add(msg.id);
    if (msg.id > lastId) lastId = msg.id;
    let payload;
    try {
      payload = await decrypt(key, msg.blob);
    } catch {
      return; // wrong key or corrupt — skip
    }
    // Only render message kinds this client understands (a legacy untyped
    // payload counts as chat). Already in `seen`, so it won't be re-evaluated.
    if (!acceptsMessageType(payload.type)) return;

    // Seed reaction state from history (live "msg" frames carry none yet).
    if (Array.isArray(msg.reactions)) {
      reactionState.set(msg.id, msg.reactions.map((r) => ({ emoji: r.emoji, count: r.count })));
      const mineSet = new Set(msg.reactions.filter((r) => r.mine).map((r) => r.emoji));
      if (mineSet.size) myReactions.set(msg.id, mineSet);
    }

    // Count this reply against its parent (once per message, thanks to `seen`).
    if (payload.replyTo && payload.replyTo.id) bumpReplyCount(payload.replyTo.id);

    const mine = payload.name === session.name;
    const el = document.createElement("div");
    el.className = "msg " + (mine ? "me" : "them");
    el.dataset.id = msg.id;
    if (payload.replyTo && payload.replyTo.id) el.dataset.replyTo = payload.replyTo.id;
    // Grouping keys for the tighter same-run gap (.cont, see refreshGrouping).
    el.dataset.sender = mine ? "me" : "them:" + payload.name;
    el.dataset.minute = Math.floor((payload.ts || msg.created_at * 1000) / 60000);
    // Message time (ms), used to place the time separators (see refreshSeparator).
    el.dataset.t = payload.ts || msg.created_at * 1000;
    if (!mine) {
      const n = document.createElement("div");
      n.className = "name";
      n.textContent = payload.name;
      el.appendChild(n);
    }

    const bubbleRow = document.createElement("div");
    bubbleRow.className = "bubble-row";

    const content = document.createElement("div");
    content.className = "content";
    decorateContent(content, msg.id, msg.created_at, payload, mine, !!msg.edited_at);
    bubbleRow.appendChild(content);
    el.appendChild(bubbleRow);

    const replyMeta = { id: msg.id, name: payload.name, snippet: replySnippet(payload) };

    // Keep the payload + send time so the menu can offer Edit (own, in-window
    // messages) and an edit can re-encrypt preserving everything but the text.
    msgPayloads.set(msg.id, payload);
    msgCreatedAt.set(msg.id, msg.created_at);

    // React, reply, or edit: double-tap on touch, press-and-hold on desktop.
    attachReact(el, msg.id, { replyMeta, mine, createdAt: msg.created_at });

    const reactions = document.createElement("div");
    reactions.className = "reactions";
    el.appendChild(reactions);
    reactionEls.set(msg.id, reactions);

    // "N Replies" tag (filled in as replies to this message arrive).
    const replyCount = document.createElement("div");
    replyCount.className = "reply-count";
    replyCount.hidden = true;
    replyCount.onclick = () => {
      const first = feed.querySelector('[data-reply-to="' + msg.id + '"]');
      if (first) scrollToMessage(first.dataset.id);
    };
    el.appendChild(replyCount);
    replyCountEls.set(msg.id, replyCount);
    paintReplyCount(msg.id); // reflect replies that may already have arrived

    const atBottom =
      !opts.before && feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
    if (opts.before) feed.insertBefore(el, opts.before);
    else feed.appendChild(el);
    renderReactionsFor(msg.id);
    // Place separators before grouping: a separator sits between two messages and
    // the .cont check reads the immediate previous sibling, so it must see the
    // separator first. Refresh this message and the one that now follows it.
    const nextMsg = nextMsgOf(el);
    refreshSeparator(el);
    refreshSeparator(nextMsg);
    refreshGrouping(el);
    refreshGrouping(nextMsg);
    if (!opts.noScroll && (atBottom || mine)) feed.scrollTop = feed.scrollHeight;
  }

  // Apply an authoritative edit broadcast: re-decrypt and rebuild that message's
  // text in place, and mark it "Edited". The editor sees their own change this
  // way too (same echo-driven flow as sending). No-op if the message isn't in the
  // loaded window.
  async function applyEdit(msg) {
    let payload;
    try {
      payload = await decrypt(key, msg.blob);
    } catch {
      return;
    }
    msgPayloads.set(msg.id, payload);
    const el = feed.querySelector('[data-id="' + msg.id + '"]');
    if (!el) return;
    const content = el.querySelector(".content");
    // Rebuild content in place (fillContent clears it) and stamp the "Edited"
    // label. Time/separators/grouping are unchanged — an edit keeps the send time.
    if (content) {
      decorateContent(content, msg.id, msgCreatedAt.get(msg.id) || 0, payload, payload.name === session.name, true);
    }
  }

  // Repaint the reaction chips for one message from current state.
  function renderReactionsFor(msgId) {
    const container = reactionEls.get(msgId);
    if (!container) return;
    const list = reactionState.get(msgId) || [];
    const mineSet = myReactions.get(msgId) || new Set();
    container.innerHTML = "";
    for (const r of list) {
      if (!r.count) continue;
      const chip = document.createElement("button");
      chip.type = "button";
      chip.className = "reaction-chip" + (mineSet.has(r.emoji) ? " mine" : "");
      chip.textContent = r.emoji + " " + r.count;
      chip.onclick = () => toggleReaction(msgId, r.emoji);
      container.appendChild(chip);
    }
  }

  // Toggle my reaction: update local state optimistically, then tell the server.
  // The authoritative counts come back via the "reaction" broadcast.
  function toggleReaction(msgId, emoji) {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    let mineSet = myReactions.get(msgId);
    if (!mineSet) {
      mineSet = new Set();
      myReactions.set(msgId, mineSet);
    }
    const adding = !mineSet.has(emoji);
    let list = reactionState.get(msgId);
    if (!list) {
      list = [];
      reactionState.set(msgId, list);
    }
    const idx = list.findIndex((r) => r.emoji === emoji);
    if (adding) {
      mineSet.add(emoji);
      if (idx >= 0) list[idx].count++;
      else list.push({ emoji, count: 1 });
    } else {
      mineSet.delete(emoji);
      if (idx >= 0) {
        list[idx].count--;
        if (list[idx].count <= 0) list.splice(idx, 1);
      }
    }
    renderReactionsFor(msgId);
    ws.send(JSON.stringify({ type: adding ? "react" : "unreact", message_id: msgId, emoji }));
  }

  let pickerEl = null;
  let pickerCloser = null;
  function closeReactionPicker() {
    if (pickerEl) pickerEl.remove();
    pickerEl = null;
    if (pickerCloser) {
      document.removeEventListener("click", pickerCloser);
      document.removeEventListener("scroll", pickerCloser, true);
      pickerCloser = null;
    }
  }
  function openReactionPicker(x, y, onPick, onReply, onEdit) {
    closeReactionPicker();
    pickerEl = document.createElement("div");
    pickerEl.className = "emoji-picker";
    for (const e of REACTIONS) {
      const b = document.createElement("button");
      b.type = "button";
      b.className = "emoji-opt";
      b.textContent = e;
      b.onclick = (ev) => {
        ev.stopPropagation();
        onPick(e);
        closeReactionPicker();
      };
      pickerEl.appendChild(b);
    }
    const addAction = (icon, label, fn) => {
      const a = document.createElement("button");
      a.type = "button";
      a.className = "picker-action";
      a.innerHTML = icon;
      a.setAttribute("aria-label", label);
      a.onclick = (ev) => {
        ev.stopPropagation();
        fn();
        closeReactionPicker();
      };
      pickerEl.appendChild(a);
    };
    if (onReply) addAction(ICON_REPLY, "Reply", onReply);
    if (onEdit) addAction(ICON_EDIT, "Edit", onEdit);
    document.body.appendChild(pickerEl);
    // Centre the picker above the press point, clamped to the viewport.
    const pw = pickerEl.offsetWidth;
    const ph = pickerEl.offsetHeight;
    let top = y - ph - 12;
    if (top < 8) top = y + 16;
    let left = Math.max(8, Math.min(x - pw / 2, window.innerWidth - pw - 8));
    pickerEl.style.top = top + "px";
    pickerEl.style.left = left + "px";
    pickerCloser = (ev) => {
      if (pickerEl && !pickerEl.contains(ev.target)) closeReactionPicker();
    };
    setTimeout(() => {
      document.addEventListener("click", pickerCloser);
      document.addEventListener("scroll", pickerCloser, true);
    }, 0);
  }

  // Touch reacts with a double-tap (leaving long-press free for text selection)
  // and swipe-right to reply; desktop reacts with a press-and-hold.
  function attachReact(el, msgId, ctx) {
    if (isCoarse) {
      attachDoubleTap(el, msgId, ctx);
      attachSwipeReply(el, ctx.replyMeta);
    } else {
      attachLongPress(el, msgId, ctx);
    }
  }

  // Swipe a message to the right (touch) to reply to it — à la Messages/WhatsApp.
  // The message follows the finger; release past the threshold opens the reply.
  // touch-action: pan-y (CSS) lets vertical scrolling stay native while we take
  // horizontal drags; a small reply arrow fades in as you drag.
  function attachSwipeReply(el, replyMeta) {
    const TRIGGER = 56;
    const MAX = 80;
    let startX = 0;
    let startY = 0;
    let dx = 0;
    let mode = ""; // "" undecided, "swipe", or "no" (vertical/other)
    let icon = null;

    const cleanup = (animate) => {
      if (icon) {
        icon.remove();
        icon = null;
      }
      if (animate) {
        el.style.transition = "transform 0.18s ease";
        el.style.transform = "translateX(0)";
        const done = () => {
          el.style.transition = "";
          el.style.transform = "";
          el.removeEventListener("transitionend", done);
        };
        el.addEventListener("transitionend", done);
      } else {
        el.style.transition = "";
        el.style.transform = "";
      }
    };

    el.addEventListener("pointerdown", (e) => {
      if (e.pointerType !== "touch") return;
      startX = e.clientX;
      startY = e.clientY;
      dx = 0;
      mode = "";
    });
    el.addEventListener("pointermove", (e) => {
      if (e.pointerType !== "touch") return;
      const ax = e.clientX - startX;
      const ay = e.clientY - startY;
      if (mode === "") {
        if (Math.abs(ax) < 10 && Math.abs(ay) < 10) return;
        mode = ax > 0 && Math.abs(ax) > Math.abs(ay) * 1.3 ? "swipe" : "no";
        if (mode === "swipe") {
          icon = document.createElement("div");
          icon.className = "swipe-reply-icon";
          icon.innerHTML = ICON_REPLY;
          el.appendChild(icon);
        }
      }
      if (mode !== "swipe") return;
      dx = Math.max(0, Math.min(ax, MAX));
      el.style.transform = "translateX(" + dx + "px)";
      if (icon) icon.style.opacity = Math.min(1, dx / TRIGGER);
    });
    const onEnd = (e) => {
      if (e.pointerType && e.pointerType !== "touch") return;
      if (mode === "swipe") {
        const trigger = dx >= TRIGGER;
        cleanup(true);
        if (trigger) startReply(replyMeta);
      }
      mode = "";
    };
    el.addEventListener("pointerup", onEnd);
    el.addEventListener("pointercancel", onEnd);
  }

  // Open the message menu at (x, y). Edit only appears on your own messages that
  // are still within the edit window — checked here (at open time), so it falls
  // away as the window lapses.
  function openMessageMenu(x, y, msgId, ctx) {
    const canEdit =
      ctx.mine && Date.now() - ctx.createdAt * 1000 < EDIT_WINDOW_MS;
    openReactionPicker(
      x,
      y,
      (emoji) => toggleReaction(msgId, emoji),
      () => startReply(ctx.replyMeta),
      canEdit ? () => startEdit(msgId) : null
    );
  }

  // Double-tap to react (touch). Two taps within 320ms near the same spot.
  function attachDoubleTap(el, msgId, ctx) {
    let lastT = 0;
    let lx = 0;
    let ly = 0;
    el.addEventListener("pointerup", (e) => {
      if (e.pointerType === "mouse") return;
      const t = e.timeStamp;
      if (t - lastT < 320 && Math.abs(e.clientX - lx) < 30 && Math.abs(e.clientY - ly) < 30) {
        e.preventDefault();
        lastT = 0;
        openMessageMenu(e.clientX, e.clientY, msgId, ctx);
      } else {
        lastT = t;
        lx = e.clientX;
        ly = e.clientY;
      }
    });
  }

  // Press-and-hold (mouse) on a message opens the reaction picker.
  function attachLongPress(el, msgId, ctx) {
    let timer = null;
    let sx = 0;
    let sy = 0;
    let fired = false;
    const clear = () => {
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
    };
    el.addEventListener("pointerdown", (e) => {
      if (e.pointerType === "mouse" && e.button !== 0) return;
      fired = false;
      sx = e.clientX;
      sy = e.clientY;
      clear();
      timer = setTimeout(() => {
        timer = null;
        fired = true;
        openMessageMenu(e.clientX, e.clientY, msgId, ctx);
      }, 450);
    });
    el.addEventListener("pointermove", (e) => {
      if (timer && (Math.abs(e.clientX - sx) > 10 || Math.abs(e.clientY - sy) > 10)) clear();
    });
    el.addEventListener("pointerup", clear);
    el.addEventListener("pointercancel", clear);
    // Swallow the click that follows a long-press so links/lightbox don't fire too.
    el.addEventListener(
      "click",
      (e) => {
        if (fired) {
          e.preventDefault();
          e.stopPropagation();
          fired = false;
        }
      },
      true
    );
  }

  // ---- link previews ----
  const previewCache = new Map(); // href -> Promise<preview|null>

  function firstLink(text) {
    for (const t of tokenizeText(text || "")) if (t.href) return t.href;
    return null;
  }

  function fetchPreview(href) {
    if (previewCache.has(href)) return previewCache.get(href);
    const p = fetch(
      `/api/unfurl?token=${encodeURIComponent(session.token)}&url=${encodeURIComponent(href)}`
    )
      .then((r) => (r.ok ? r.json() : null))
      .then((pv) => (pv && pv.ok ? pv : null))
      .catch(() => null);
    previewCache.set(href, p);
    return p;
  }

  async function addLinkPreview(content, text) {
    const href = firstLink(text);
    if (!href) return;
    const pv = await fetchPreview(href);
    if (!pv || (!pv.title && !pv.image)) return;

    const card = document.createElement("a");
    card.className = "link-preview";
    card.href = href;
    card.target = "_blank";
    card.rel = "noopener noreferrer";
    if (pv.image) {
      const im = document.createElement("img");
      im.className = "lp-image";
      im.src = pv.image;
      im.loading = "lazy";
      im.referrerPolicy = "no-referrer";
      im.onerror = () => im.remove();
      card.appendChild(im);
    }
    const body = document.createElement("div");
    body.className = "lp-body";
    if (pv.title) {
      const tt = document.createElement("div");
      tt.className = "lp-title";
      tt.textContent = pv.title;
      body.appendChild(tt);
    }
    if (pv.description) {
      const d = document.createElement("div");
      d.className = "lp-desc";
      d.textContent = pv.description;
      body.appendChild(d);
    }
    const host = document.createElement("div");
    host.className = "lp-host";
    try {
      host.textContent = new URL(href).hostname.replace(/^www\./, "");
    } catch {}
    body.appendChild(host);
    card.appendChild(body);

    const atBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 160;
    content.appendChild(card);
    if (atBottom) feed.scrollTop = feed.scrollHeight;
  }

  // ---- attachments ----
  async function fetchBlob(id) {
    const res = await fetch(
      `/api/blob/${encodeURIComponent(id)}?token=${encodeURIComponent(session.token)}`
    );
    if (!res.ok) return null;
    return new Uint8Array(await res.arrayBuffer());
  }

  // Build the element for one attachment. Images render inline (decrypted to an
  // object URL); everything else becomes a download chip.
  function renderAttachment(att) {
    if (att.type && att.type.startsWith("image/")) {
      const wrap = document.createElement("div");
      wrap.className = "msg-image-wrap";
      const img = document.createElement("img");
      img.className = "msg-image";
      img.alt = att.name || "image";
      if (att.w && att.h) img.style.aspectRatio = att.w + " / " + att.h;
      img.addEventListener("click", () => {
        if (img.src) openLightbox(img.src, img.alt);
      });
      loadAttachmentImage(att, img);
      wrap.appendChild(img);
      return wrap;
    }
    const a = document.createElement("a");
    a.className = "file-chip";
    a.href = "#";
    a.textContent =
      "📎 " + (att.name || "file") + (att.size ? " · " + formatBytes(att.size) : "");
    a.onclick = (e) => {
      e.preventDefault();
      downloadAttachment(att);
    };
    return a;
  }

  async function loadAttachmentImage(att, img) {
    try {
      const bytes = await fetchBlob(att.id);
      if (!bytes) return;
      const plain = await decryptBytes(key, bytes);
      const url = URL.createObjectURL(
        new Blob([plain], { type: att.type || "application/octet-stream" })
      );
      const wasAtBottom =
        feed.scrollHeight - feed.scrollTop - feed.clientHeight < 120;
      img.onload = () => {
        if (wasAtBottom) feed.scrollTop = feed.scrollHeight;
      };
      img.src = url;
    } catch {
      // decryption failed (wrong key / corrupt) — leave the placeholder
    }
  }

  async function downloadAttachment(att) {
    const bytes = await fetchBlob(att.id);
    if (!bytes) return;
    let plain;
    try {
      plain = await decryptBytes(key, bytes);
    } catch {
      return;
    }
    const url = URL.createObjectURL(
      new Blob([plain], { type: att.type || "application/octet-stream" })
    );
    const a = document.createElement("a");
    a.href = url;
    a.download = att.name || "download";
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 10000);
  }

  // 1) Load recent history — just the last PAGE_SIZE; older pages load on
  //    scroll-up. Render without per-message scrolling, then jump to the bottom
  //    once (no animation). Show a spinner only if the load/decrypt is slow.
  let oldestId = 0;
  let hasMoreOlder = false;
  let loadingOlder = false;

  const loadTimer = setTimeout(showChatLoading, 500);
  const history = await fetchMessages(session.token, { limit: PAGE_SIZE });
  for (const m of history) await render(m, { noScroll: true });
  clearTimeout(loadTimer);
  hideChatLoading();
  if (history.length) {
    oldestId = history[0].id;
    hasMoreOlder = history.length >= PAGE_SIZE;
  }
  feed.scrollTop = feed.scrollHeight; // instant jump to the bottom

  // Cursor-paginate older history when scrolled near the top, preserving position.
  async function loadOlder() {
    if (loadingOlder || !hasMoreOlder || !oldestId) return;
    loadingOlder = true;
    const page = await fetchMessages(session.token, { before: oldestId, limit: PAGE_SIZE });
    if (page.length) {
      const prevHeight = feed.scrollHeight;
      const prevTop = feed.scrollTop;
      // Insert before the oldest loaded *message* (not feed.firstChild, which may
      // be a time separator that refreshSeparator removes mid-loop).
      const anchor = feed.querySelector(".msg");
      for (const m of page) await render(m, { before: anchor, noScroll: true });
      feed.scrollTop = prevTop + (feed.scrollHeight - prevHeight); // hold position
      oldestId = page[0].id;
    }
    if (page.length < PAGE_SIZE) hasMoreOlder = false;
    loadingOlder = false;
  }
  feed.addEventListener("scroll", () => {
    if (feed.scrollTop < 200) loadOlder();
  });

  // 2) Live updates over WebSocket, with reconnect + gap fill. (ws declared above.)
  let pingTimer = null;
  // Only surface "Reconnecting…" once an outage has actually persisted — quick
  // blips reconnect within ~1.5s and shouldn't flash anything at all.
  let reconnectBannerTimer = null;
  const clearReconnectBanner = () => {
    if (reconnectBannerTimer) clearTimeout(reconnectBannerTimer);
    reconnectBannerTimer = null;
  };
  const stopPing = () => {
    if (pingTimer) clearInterval(pingTimer);
    pingTimer = null;
  };
  // App-level keepalive: idle proxies drop WebSockets after ~60s, which caused the
  // "Reconnecting…" flicker. A small ping every 25s keeps the socket alive. The
  // server ignores unknown message types.
  const startPing = () => {
    stopPing();
    pingTimer = setInterval(() => {
      if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "ping" }));
    }, 25000);
  };
  function connect() {
    const proto = location.protocol === "https:" ? "wss" : "ws";
    ws = new WebSocket(`${proto}://${location.host}/ws?token=${encodeURIComponent(session.token)}`);
    ws.onopen = async () => {
      clearReconnectBanner();
      showBanner("", false);
      startPing();
      // Fill anything missed while disconnected (loop in case the gap > a page).
      const wasAtBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
      let got = PAGE_SIZE;
      while (got >= PAGE_SIZE) {
        const missed = await fetchMessages(session.token, { after: lastId, limit: PAGE_SIZE });
        for (const m of missed) await render(m, { noScroll: true });
        got = missed.length;
      }
      if (wasAtBottom) feed.scrollTop = feed.scrollHeight;
    };
    ws.onmessage = (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === "msg") {
          render(msg);
        } else if (msg.type === "edit") {
          applyEdit(msg);
        } else if (msg.type === "reaction") {
          reactionState.set(msg.message_id, msg.reactions || []);
          renderReactionsFor(msg.message_id);
        } else if (msg.type === "typing") {
          onTyping(msg);
        }
      } catch {}
    };
    ws.onclose = () => {
      stopPing();
      // Show the pill only if we're still down after a moment (not on quick blips).
      if (!reconnectBannerTimer) {
        reconnectBannerTimer = setTimeout(() => showBanner("Reconnecting…", false), 2500);
      }
      setTimeout(connect, 1500);
    };
    ws.onerror = () => ws.close();
  }
  connect();

  // 3) Sending. Desktop: Enter sends, Shift+Enter = newline. Mobile/touch:
  //    Enter = newline, the on-screen button sends (see shouldSend).
  const form = document.getElementById("composer");
  const input = document.getElementById("text");
  const sendBtn = document.getElementById("send-btn");
  const attachBtn = document.getElementById("attach-btn");
  const fileInput = document.getElementById("file-input");
  const previewBox = document.getElementById("composer-preview");
  const replyBox = document.getElementById("composer-reply");
  const editBox = document.getElementById("composer-edit");

  // The attachment staged for the next send (uploaded already), or null.
  let pendingAttachment = null;
  // The message this composer is replying to ({id, name, snippet}), or null.
  let replyingTo = null;
  // The id of the message being edited, or null. Editing and replying are
  // mutually exclusive — starting one cancels the other.
  let editingId = null;

  // Begin replying to a message: stage the parent and show a cancelable banner
  // above the composer. Independent of any staged attachment.
  function startReply(meta) {
    if (!meta) return;
    // Keep the latest message pinned if you were already at the bottom, but don't
    // yank you down if you scrolled up to reply to an older message.
    const atBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
    replyingTo = meta;
    replyBox.classList.remove("hidden");
    replyBox.innerHTML = "";
    const bar = document.createElement("div");
    bar.className = "reply-bar";
    const icon = document.createElement("span");
    icon.className = "reply-bar-icon";
    icon.innerHTML = ICON_REPLY;
    const body = document.createElement("div");
    body.className = "reply-bar-body";
    const who = document.createElement("div");
    who.className = "reply-bar-name";
    who.textContent = "Replying to " + (meta.name || "");
    const txt = document.createElement("div");
    txt.className = "reply-bar-text";
    txt.textContent = meta.snippet || "";
    body.appendChild(who);
    body.appendChild(txt);
    const x = document.createElement("button");
    x.type = "button";
    x.className = "reply-bar-cancel";
    x.innerHTML = ICON_X;
    x.setAttribute("aria-label", "Cancel reply");
    x.onclick = cancelReply;
    bar.appendChild(icon);
    bar.appendChild(body);
    bar.appendChild(x);
    replyBox.appendChild(bar);
    if (atBottom) feed.scrollTop = feed.scrollHeight;
    input.focus();
  }

  function cancelReply() {
    replyingTo = null;
    replyBox.classList.add("hidden");
    replyBox.innerHTML = "";
  }

  // Begin editing your own (in-window) message: load its text into the composer
  // and show a cancelable banner. Sending replaces the message in place.
  function startEdit(id) {
    const payload = msgPayloads.get(id);
    if (!payload) return;
    cancelReply();
    editingId = id;
    input.value = payload.text || "";
    autosize();
    syncSendBtn();
    editBox.classList.remove("hidden");
    editBox.innerHTML = "";
    const bar = document.createElement("div");
    bar.className = "reply-bar";
    const icon = document.createElement("span");
    icon.className = "reply-bar-icon";
    icon.innerHTML = ICON_EDIT;
    const body = document.createElement("div");
    body.className = "reply-bar-body";
    const who = document.createElement("div");
    who.className = "reply-bar-name";
    who.textContent = "Editing message";
    const txt = document.createElement("div");
    txt.className = "reply-bar-text";
    txt.textContent = replySnippet(payload);
    body.appendChild(who);
    body.appendChild(txt);
    const x = document.createElement("button");
    x.type = "button";
    x.className = "reply-bar-cancel";
    x.innerHTML = ICON_X;
    x.setAttribute("aria-label", "Cancel edit");
    x.onclick = cancelEdit;
    bar.appendChild(icon);
    bar.appendChild(body);
    bar.appendChild(x);
    editBox.appendChild(bar);
    input.focus();
    input.setSelectionRange(input.value.length, input.value.length);
  }

  function cancelEdit() {
    editingId = null;
    editBox.classList.add("hidden");
    editBox.innerHTML = "";
    input.value = "";
    autosize();
    syncSendBtn();
  }

  const syncSendBtn = () => {
    sendBtn.hidden = input.value.trim() === "" && !pendingAttachment;
  };
  const autosize = () => {
    input.style.height = "auto";
    // +2 compensates for the border (border-box scrollHeight excludes it), so a
    // single line renders at 40px — matching the attach button.
    input.style.height = Math.min(input.scrollHeight + 2, 140) + "px";
  };

  // In native embed mode, tell the shell whether an attachment is staged so its
  // (native) send button can enable for an image-only message. No-op in a plain
  // browser, where window.webkit is undefined.
  function notifyNativeStaged(staged) {
    if (!embedded) return;
    try { window.webkit?.messageHandlers?.lchat?.postMessage({ staged }); } catch (e) {}
  }

  // Surface an attachment problem to the native shell so it can alert the user
  // (rather than the upload silently failing). No-op in a plain browser.
  function notifyNativeError(message) {
    if (!embedded) return;
    try { window.webkit?.messageHandlers?.lchat?.postMessage({ error: String(message || "") }); } catch (e) {}
  }

  function clearPreview() {
    pendingAttachment = null;
    previewBox.classList.add("hidden");
    previewBox.innerHTML = "";
    syncSendBtn();
    notifyNativeStaged(false);
    feed.scrollTop = feed.scrollHeight;
  }

  function showPreview(file, uploading, meta) {
    previewBox.classList.remove("hidden");
    previewBox.innerHTML = "";
    const chip = document.createElement("div");
    chip.className = "preview-chip";
    if (file.type && file.type.startsWith("image/")) {
      const img = document.createElement("img");
      img.src = URL.createObjectURL(file);
      chip.appendChild(img);
    } else {
      const ic = document.createElement("div");
      ic.className = "preview-file";
      ic.textContent = "📎";
      chip.appendChild(ic);
    }
    const label = document.createElement("div");
    label.className = "preview-name";
    label.textContent = uploading
      ? "Uploading… " + file.name
      : (meta ? meta.name : file.name) + " · " + formatBytes(meta ? meta.size : file.size);
    chip.appendChild(label);
    if (!uploading) {
      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "preview-remove";
      rm.innerHTML = ICON_X;
      rm.setAttribute("aria-label", "Remove attachment");
      rm.onclick = clearPreview;
      chip.appendChild(rm);
    }
    previewBox.appendChild(chip);
    // The preview takes vertical space below the feed; keep the latest message
    // in view rather than letting the preview cover it.
    feed.scrollTop = feed.scrollHeight;
  }

  // Downscale large images in the browser before upload (there's no server-side
  // proxy — the server only ever sees ciphertext). Re-encoding also strips EXIF/
  // GPS. Returns { blob, type, w, h } or null to upload the file unchanged.
  // Animated GIFs are skipped so they keep animating.
  async function processImage(file) {
    if (!file.type || !file.type.startsWith("image/") || file.type === "image/gif") {
      return null;
    }
    let bmp;
    try {
      bmp = await createImageBitmap(file);
    } catch {
      return null; // can't decode (e.g. unsupported) — upload as-is
    }
    const ow = bmp.width;
    const oh = bmp.height;
    const scale = Math.min(1, MAX_IMAGE_DIM / Math.max(ow, oh));
    // Small enough already and not heavy → keep original bytes (best quality).
    if (scale === 1 && file.size <= 1_500_000) {
      if (bmp.close) bmp.close();
      return { blob: file, type: file.type, w: ow, h: oh };
    }
    const w = Math.round(ow * scale);
    const h = Math.round(oh * scale);
    const canvas = document.createElement("canvas");
    canvas.width = w;
    canvas.height = h;
    canvas.getContext("2d").drawImage(bmp, 0, 0, w, h);
    if (bmp.close) bmp.close();
    const outType = file.type === "image/png" ? "image/png" : "image/jpeg";
    const blob = await new Promise((res) => canvas.toBlob(res, outType, 0.85));
    if (!blob) return { blob: file, type: file.type, w: ow, h: oh };
    return { blob, type: outType, w, h };
  }

  // Encrypt and upload a file, returning its attachment metadata (or null).
  async function uploadFile(file) {
    let blob = file;
    let type = file.type || "application/octet-stream";
    let w, h;
    const processed = await processImage(file).catch(() => null);
    if (processed) {
      blob = processed.blob;
      type = processed.type;
      w = processed.w;
      h = processed.h;
    }
    const bytes = new Uint8Array(await blob.arrayBuffer());
    if (bytes.length > MAX_UPLOAD) {
      showBanner("That file is too big (max 10 MB).", true);
      return null;
    }
    const enc = await encryptBytes(key, bytes);
    const res = await fetch(
      `/api/upload?token=${encodeURIComponent(session.token)}`,
      { method: "POST", headers: { "Content-Type": "application/octet-stream" }, body: enc }
    );
    if (!res.ok) return null;
    const { id } = await res.json();
    const meta = { id, name: file.name || "file", type, size: bytes.length };
    if (w && h) {
      meta.w = w;
      meta.h = h;
    }
    return meta;
  }

  // Shared by the picker, drag-and-drop, and paste: stage one file for sending.
  async function stageFile(file) {
    if (!file) return;
    showBanner("", false);
    showPreview(file, true);
    const meta = await uploadFile(file);
    if (!meta) {
      clearPreview();
      showBanner("Couldn't upload that file. Try again.", true);
      notifyNativeError("Couldn't upload that file. Try again.");
      return;
    }
    pendingAttachment = meta;
    showPreview(file, false, meta);
    syncSendBtn();
    notifyNativeStaged(true);
    input.focus();
  }

  attachBtn.onclick = () => fileInput.click();
  fileInput.onchange = () => {
    const file = fileInput.files[0];
    fileInput.value = ""; // allow picking the same file again later
    stageFile(file);
  };

  // Paste an image straight from the clipboard.
  input.addEventListener("paste", (e) => {
    const items = (e.clipboardData && e.clipboardData.items) || [];
    for (const it of items) {
      if (it.type && it.type.startsWith("image/")) {
        const file = it.getAsFile();
        if (file) {
          e.preventDefault();
          stageFile(file);
        }
        break;
      }
    }
  });

  // Drag-and-drop a photo/file onto the chat.
  const chatEl = app.querySelector(".chat");
  const dropOverlay = document.getElementById("drop-overlay");
  const hasFiles = (e) =>
    !!e.dataTransfer && Array.from(e.dataTransfer.types || []).includes("Files");
  // Stop the browser from navigating to a file dropped anywhere on the page.
  for (const t of ["dragover", "drop"]) {
    document.addEventListener(t, (e) => {
      if (hasFiles(e)) e.preventDefault();
    });
  }
  let dragDepth = 0;
  chatEl.addEventListener("dragenter", (e) => {
    if (!hasFiles(e)) return;
    dragDepth++;
    dropOverlay.classList.remove("hidden");
  });
  chatEl.addEventListener("dragleave", (e) => {
    if (!hasFiles(e)) return;
    dragDepth--;
    if (dragDepth <= 0) {
      dragDepth = 0;
      dropOverlay.classList.add("hidden");
    }
  });
  chatEl.addEventListener("drop", (e) => {
    if (!hasFiles(e)) return;
    e.preventDefault();
    dragDepth = 0;
    dropOverlay.classList.add("hidden");
    const file = e.dataTransfer.files && e.dataTransfer.files[0];
    if (file) stageFile(file);
  });

  // ---- outgoing typing indicator ----
  // typingBeat: the interval re-broadcasting while you actively type.
  // typingIdle: stops the beat once you pause (receivers then expire it).
  let typingBeat = null;
  let typingIdle = null;

  async function sendTyping() {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    // Name + expiry ride encrypted, so the server stays a blind relay.
    const blob = await encrypt(key, {
      type: MESSAGE_TYPE_TYPING,
      name: session.name,
      expiry: TYPING_EXPIRY_S,
    });
    ws.send(JSON.stringify({ type: "typing", blob }));
  }

  function stopTyping() {
    if (typingBeat) clearInterval(typingBeat);
    if (typingIdle) clearTimeout(typingIdle);
    typingBeat = null;
    typingIdle = null;
  }

  // Called on each keystroke while there's text: beat now if we weren't already,
  // then keep beating every interval until a pause stops us.
  function noteTyping() {
    if (!typingBeat) {
      sendTyping();
      typingBeat = setInterval(sendTyping, TYPING_INTERVAL_MS);
    }
    if (typingIdle) clearTimeout(typingIdle);
    typingIdle = setTimeout(stopTyping, TYPING_INTERVAL_MS);
  }

  const send = async () => {
    const text = input.value.trim();
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    stopTyping(); // sending means you've stopped typing this message

    // Edit path: replace an existing message's text in place. Re-check the window
    // here (it may have lapsed while typing) so we don't silently drop the edit —
    // the server would reject it and no echo would come back.
    if (editingId != null) {
      const orig = msgPayloads.get(editingId);
      if (!text || !orig) return; // editing can't blank a message (text-only v1)
      if (Date.now() - (msgCreatedAt.get(editingId) || 0) * 1000 >= EDIT_WINDOW_MS) {
        toast("Too late to edit this message");
        return; // keep the composer populated so nothing is lost
      }
      const id = editingId;
      const blob = await encrypt(key, { ...orig, text });
      cancelEdit();
      ws.send(JSON.stringify({ type: "edit", message_id: id, blob }));
      return;
    }

    if (!text && !pendingAttachment) return;
    const payload = { type: MESSAGE_TYPE_CHAT, name: session.name, text, ts: Date.now() };
    if (pendingAttachment) payload.attachments = [pendingAttachment];
    // Carry the reply link inside the encrypted payload (the server never learns
    // the thread structure). The snippet keeps the quote self-contained.
    if (replyingTo) payload.replyTo = replyingTo;
    input.value = "";
    clearPreview();
    cancelReply();
    autosize();
    const blob = await encrypt(key, payload);
    ws.send(JSON.stringify({ type: "msg", blob }));
  };
  // The native composer drives the same send() path, so all crypto + WebSocket
  // logic stays here (one implementation). It routes through the hidden textarea
  // so a staged reply (replyingTo, set by tapping a bubble) still rides along.
  if (embedded) {
    window.lchatNative = {
      // Returns whether the message was accepted for sending, so the native
      // composer only clears its field on success — if the socket isn't open yet
      // (e.g. sending the instant the chat opens), the text is kept for retry.
      // An empty message with a staged attachment is valid (image-only send).
      sendText(t) {
        if (!ws || ws.readyState !== WebSocket.OPEN) return false;
        const text = typeof t === "string" ? t : "";
        if (!text.trim() && !pendingAttachment) return false;
        input.value = text;
        send();
        return true;
      },
      // The native + button hands {b64, name, type} here (a single object so the
      // native side can pass it via evaluateJavaScript); we reuse the web
      // upload+encrypt+preview path (stageFile) so the attachment shows above the
      // native composer and rides along with the next send — exactly like a
      // drag-drop. Fire-and-forget: stageFile posts {staged:true} on success and
      // {error} on failure via the native message handler. Staging uses HTTP
      // upload, so it doesn't need the WebSocket open.
      async stageAttachment(arg) {
        try {
          const b64 = (arg && arg.b64) || "";
          const name = (arg && arg.name) || "file";
          const type = (arg && arg.type) || "application/octet-stream";
          const bin = atob(b64);
          const bytes = new Uint8Array(bin.length);
          for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
          const file = new File([bytes], name, { type });
          await stageFile(file);
        } catch (e) {
          console.log("[lchat] stageAttachment failed", e);
          notifyNativeError("Couldn't attach that file.");
        }
      },
    };
  }
  input.addEventListener("input", () => {
    autosize();
    syncSendBtn();
    if (input.value.trim()) noteTyping();
    else stopTyping();
  });
  input.addEventListener("keydown", (e) => {
    if (shouldSend(e, isCoarse)) {
      e.preventDefault();
      send();
    }
  });
  form.addEventListener("submit", (e) => {
    e.preventDefault();
    send();
  });
  syncSendBtn();
  input.focus();
}

// params: { after, before, limit } — see the /api/messages handler.
async function fetchMessages(token, params = {}) {
  const qs = new URLSearchParams({ token });
  for (const [k, v] of Object.entries(params)) {
    if (v !== undefined && v !== null) qs.set(k, v);
  }
  const res = await fetch(`/api/messages?${qs.toString()}`);
  if (!res.ok) return [];
  const data = await res.json();
  return data.messages || [];
}

function formatTime(ms) {
  const d = new Date(ms);
  return d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}

function sameDay(a, b) {
  const da = new Date(a);
  const db = new Date(b);
  return (
    da.getFullYear() === db.getFullYear() &&
    da.getMonth() === db.getMonth() &&
    da.getDate() === db.getDate()
  );
}

// "Today" / "Yesterday" / a weekday (within the past week) / a date, for the
// time-separator day label.
function dayLabel(ms) {
  const now = Date.now();
  if (sameDay(ms, now)) return "Today";
  if (sameDay(ms, now - 86400000)) return "Yesterday";
  const d = new Date(ms);
  if (now - ms < 7 * 86400000) return d.toLocaleDateString([], { weekday: "long" });
  const sameYear = new Date(now).getFullYear() === d.getFullYear();
  return d.toLocaleDateString(
    [],
    sameYear ? { month: "short", day: "numeric" } : { month: "short", day: "numeric", year: "numeric" }
  );
}

// A centered separator that opens a burst. `withDay` prepends a bold day label
// ("Today 9:41 AM"); a within-day gap shows just the time ("2:15 PM").
function buildTimeSeparator(ms, withDay) {
  const sep = document.createElement("div");
  sep.className = "time-sep";
  if (withDay) {
    const day = document.createElement("strong");
    day.textContent = dayLabel(ms);
    sep.appendChild(day);
    sep.appendChild(document.createTextNode(" " + formatTime(ms)));
  } else {
    sep.textContent = formatTime(ms);
  }
  return sep;
}

// Append message text to an element, turning URLs into links. Builds DOM nodes
// only (text nodes + anchors with validated http(s) hrefs) — never innerHTML, so
// message content can't inject markup.
function appendText(el, text) {
  for (const tok of tokenizeText(text || "")) {
    if (tok.href && /^https?:\/\//i.test(tok.href)) {
      const a = document.createElement("a");
      a.href = tok.href;
      a.textContent = tok.text;
      a.target = "_blank";
      a.rel = "noopener noreferrer";
      el.appendChild(a);
    } else if (tok.text) {
      el.appendChild(document.createTextNode(tok.text));
    }
  }
}

function showBanner(text, warn) {
  const b = document.getElementById("banner");
  if (!b) return;
  b.textContent = text;
  b.classList.toggle("hidden", !text);
  b.classList.toggle("warn", !!warn);
}

let toastTimer;
function toast(msg) {
  const t = document.getElementById("toast");
  if (!t) return;
  t.textContent = msg;
  t.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove("show"), 1800);
}
